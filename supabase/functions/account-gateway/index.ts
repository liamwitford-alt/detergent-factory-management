import { createClient } from "npm:@supabase/supabase-js@2.95.0";

const corsOrigins = new Set([
  "https://liamwitford-alt.github.io",
  "http://localhost:5500",
  "http://127.0.0.1:5500",
]);

const categories = new Set([
  "employee_payroll",
  "employee_advances",
  "employee_private_records",
  "financial_reports",
]);

const categoryLabels: Record<string, string> = {
  employee_payroll: "الرواتب والخصومات",
  employee_advances: "السلف والقروض",
  employee_private_records: "بيانات الموظفين والحضور والملفات والجزاءات والإجازات",
  financial_reports: "التقارير المالية",
};

function response(req: Request, body: unknown, status = 200) {
  const origin = req.headers.get("Origin") ?? "";
  const allowOrigin = corsOrigins.has(origin) ? origin : "https://liamwitford-alt.github.io";
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      "Content-Type": "application/json; charset=utf-8",
      "Access-Control-Allow-Origin": allowOrigin,
      "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
      "Access-Control-Allow-Methods": "POST, OPTIONS",
      "Vary": "Origin",
    },
  });
}

function requiredString(value: unknown, label: string, min = 1, max = 200) {
  if (typeof value !== "string") throw new Error(`قيمة ${label} غير صحيحة.`);
  const cleaned = value.trim();
  if (cleaned.length < min || cleaned.length > max) throw new Error(`قيمة ${label} يجب أن تكون بين ${min} و${max} حرفاً.`);
  return cleaned;
}

function createAdminClient() {
  const url = Deno.env.get("SUPABASE_URL");
  const secretJson = Deno.env.get("SUPABASE_SECRET_KEYS");
  let secret = "";
  if (secretJson) {
    try {
      secret = JSON.parse(secretJson).default ?? "";
    } catch {
      throw new Error("تعذر قراءة إعدادات مفتاح Supabase السري.");
    }
  }
  secret ||= Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
  if (!url || !secret) throw new Error("إعدادات خدمة الحسابات غير مكتملة.");
  return createClient(url, secret, {
    auth: { autoRefreshToken: false, persistSession: false, detectSessionInUrl: false },
  });
}

async function requireAdmin(req: Request, admin: ReturnType<typeof createAdminClient>) {
  const authorization = req.headers.get("Authorization") ?? "";
  const token = authorization.startsWith("Bearer ") ? authorization.slice(7) : "";
  if (!token) throw new Error("يلزم تسجيل الدخول بحساب مسؤول النظام.");

  const { data: authData, error: authError } = await admin.auth.getUser(token);
  if (authError || !authData.user) throw new Error("جلسة الدخول غير صالحة. سجّل الدخول مرة أخرى.");

  const { data: profile, error } = await admin
    .from("profiles")
    .select("id, role, is_active")
    .eq("id", authData.user.id)
    .maybeSingle();

  if (error) throw new Error("تعذر التحقق من صلاحيات مسؤول النظام.");
  if (!profile || profile.role !== "admin" || profile.is_active !== true) {
    throw new Error("هذه العملية متاحة لمسؤول النظام النشط فقط.");
  }
  return authData.user;
}

async function login(admin: ReturnType<typeof createAdminClient>, body: Record<string, unknown>) {
  const identifier = requiredString(body.identifier, "اسم المستخدم", 3, 254).toLowerCase();
  const password = requiredString(body.password, "كلمة المرور", 1, 128);

  let lookup = admin.from("account_usernames").select("user_id, auth_email");
  lookup = identifier.includes("@")
    ? lookup.eq("auth_email", identifier)
    : lookup.eq("username", identifier);

  const { data: mapping, error: mappingError } = await lookup.maybeSingle();
  if (mappingError || !mapping) {
    return response(new Request("https://internal.invalid"), { error: "بيانات الدخول غير صحيحة أو الحساب غير نشط." }, 401);
  }

  const { data: profile, error: profileError } = await admin
    .from("profiles")
    .select("role, is_active")
    .eq("id", mapping.user_id)
    .maybeSingle();

  if (profileError || !profile || profile.is_active !== true || !["admin", "owner", "viewer"].includes(profile.role)) {
    return response(new Request("https://internal.invalid"), { error: "بيانات الدخول غير صحيحة أو الحساب غير نشط." }, 401);
  }

  const { data, error } = await admin.auth.signInWithPassword({
    email: mapping.auth_email,
    password,
  });

  if (error || !data.session) {
    return response(new Request("https://internal.invalid"), { error: "بيانات الدخول غير صحيحة أو الحساب غير نشط." }, 401);
  }

  return {
    session: {
      access_token: data.session.access_token,
      refresh_token: data.session.refresh_token,
    },
  };
}

async function listViewers(admin: ReturnType<typeof createAdminClient>) {
  const { data: mappings, error: mappingError } = await admin
    .from("account_usernames")
    .select("user_id, username, created_at")
    .order("username");

  if (mappingError) throw mappingError;
  const ids = (mappings ?? []).map((row) => row.user_id);
  if (!ids.length) return { users: [] };

  const [{ data: profiles, error: profileError }, { data: permissions, error: permissionError }] = await Promise.all([
    admin.from("profiles").select("id, full_name, role, is_active").in("id", ids),
    admin.from("viewer_permissions").select("user_id, category, enabled").in("user_id", ids),
  ]);

  if (profileError) throw profileError;
  if (permissionError) throw permissionError;

  const profileById = new Map((profiles ?? []).filter((p) => p.role === "viewer").map((p) => [p.id, p]));
  const permissionByUser = new Map<string, Record<string, boolean>>();
  for (const item of permissions ?? []) {
    const current = permissionByUser.get(item.user_id) ?? {};
    current[item.category] = item.enabled === true;
    permissionByUser.set(item.user_id, current);
  }

  return {
    users: (mappings ?? [])
      .filter((m) => profileById.has(m.user_id))
      .map((m) => {
        const p = profileById.get(m.user_id)!;
        const permissions = permissionByUser.get(m.user_id) ?? {};
        for (const category of categories) permissions[category] ??= false;
        return {
          id: m.user_id,
          username: m.username,
          full_name: p.full_name ?? "",
          is_active: p.is_active === true,
          created_at: m.created_at,
          permissions,
        };
      }),
  };
}

async function createViewer(admin: ReturnType<typeof createAdminClient>, body: Record<string, unknown>) {
  const username = requiredString(body.username, "اسم المستخدم", 3, 32).toLowerCase();
  if (!/^[a-z0-9][a-z0-9._-]{2,31}$/.test(username)) {
    throw new Error("اسم المستخدم يقبل الحروف الإنجليزية الصغيرة والأرقام والنقطة والشرطة فقط.");
  }
  const fullName = requiredString(body.full_name, "اسم المراجع", 2, 100);
  const password = requiredString(body.password, "كلمة المرور", 8, 128);

  const { data: existing, error: existingError } = await admin
    .from("account_usernames")
    .select("user_id")
    .eq("username", username)
    .maybeSingle();

  if (existingError) throw existingError;
  if (existing) throw new Error("اسم المستخدم مستخدم بالفعل. اختر اسماً آخر.");

  const syntheticEmail = `viewer-${crypto.randomUUID()}@accounts.factory.invalid`;
  const { data: created, error: createError } = await admin.auth.admin.createUser({
    email: syntheticEmail,
    password,
    email_confirm: true,
    user_metadata: { full_name: fullName },
  });

  if (createError || !created.user) throw new Error(createError?.message ?? "تعذر إنشاء حساب المستخدم.");

  try {
    const { data: updatedProfile, error: profileError } = await admin
      .from("profiles")
      .update({ role: "viewer", full_name: fullName, is_active: true })
      .eq("id", created.user.id)
      .select("id")
      .maybeSingle();
    if (profileError) throw profileError;
    if (!updatedProfile) throw new Error("ملف المستخدم لم يُنشأ بصورة صحيحة.");

    const { error: mappingError } = await admin
      .from("account_usernames")
      .insert({ user_id: created.user.id, username, auth_email: syntheticEmail });
    if (mappingError) throw mappingError;

    const defaults = [...categories].map((category) => ({
      user_id: created.user!.id,
      category,
      enabled: false,
    }));
    const { error: permissionError } = await admin.from("viewer_permissions").insert(defaults);
    if (permissionError) throw permissionError;
  } catch (error) {
    await admin.auth.admin.deleteUser(created.user.id);
    throw error;
  }

  return { created: true, username };
}

async function ensureViewer(admin: ReturnType<typeof createAdminClient>, userId: string) {
  const { data: target, error } = await admin
    .from("profiles")
    .select("id, role")
    .eq("id", userId)
    .maybeSingle();
  if (error) throw error;
  if (!target || target.role !== "viewer") throw new Error("الحساب المحدد ليس حساب مراجع.");
  return target;
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return response(req, { ok: true });
  if (req.method !== "POST") return response(req, { error: "طريقة الطلب غير مدعومة." }, 405);

  try {
    const body = await req.json() as Record<string, unknown>;
    const admin = createAdminClient();
    const action = requiredString(body.action, "نوع العملية", 1, 40);

    if (action === "login") {
      const result = await login(admin, body);
      if (result instanceof Response) return response(req, await result.json(), result.status);
      return response(req, result);
    }

    const adminUser = await requireAdmin(req, admin);

    if (action === "list_viewers") {
      return response(req, await listViewers(admin));
    }

    if (action === "create_viewer") {
      return response(req, await createViewer(admin, body), 201);
    }

    const targetId = requiredString(body.user_id, "معرّف الحساب", 36, 36);
    await ensureViewer(admin, targetId);

    if (action === "set_active") {
      const active = body.active;
      if (typeof active !== "boolean") throw new Error("حالة الحساب غير صحيحة.");
      if (targetId === adminUser.id) throw new Error("لا يمكن تعطيل حسابك الحالي من هنا.");
      const { error } = await admin.from("profiles").update({ is_active: active }).eq("id", targetId);
      if (error) throw error;
      return response(req, { updated: true, is_active: active });
    }

    if (action === "reset_password") {
      if (targetId === adminUser.id) throw new Error("استخدم إعدادات حسابك لتغيير كلمة مرورك.");
      const password = requiredString(body.password, "كلمة المرور الجديدة", 8, 128);
      const { error } = await admin.auth.admin.updateUserById(targetId, { password });
      if (error) throw error;
      return response(req, { updated: true });
    }

    if (action === "set_permission") {
      const category = requiredString(body.category, "نوع البيانات", 1, 40);
      const enabled = body.enabled;
      if (!categories.has(category)) throw new Error("نوع الصلاحية غير معروف.");
      if (typeof enabled !== "boolean") throw new Error("حالة الصلاحية غير صحيحة.");
      const { error } = await admin.from("viewer_permissions").upsert({
        user_id: targetId,
        category,
        enabled,
        updated_by: adminUser.id,
        updated_at: new Date().toISOString(),
      }, { onConflict: "user_id,category" });
      if (error) throw error;
      return response(req, { updated: true, category, enabled, label: categoryLabels[category] });
    }

    return response(req, { error: "العملية المطلوبة غير معروفة." }, 400);
  } catch (error) {
    const message = error instanceof Error ? error.message : "حدث خطأ غير متوقع.";
    const status = /جلسة|تسجيل الدخول|مسؤول النظام|غير مصرح/i.test(message) ? 403 : 400;
    console.error("account-gateway error:", message);
    return response(req, { error: message }, status);
  }
});
