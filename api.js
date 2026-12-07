// שכבת נתונים: Supabase (RPC) או מצב הדגמה מקומי
window.API = (() => {
  const cfg = window.APP_CONFIG || {};
  const DEMO = !cfg.SUPABASE_URL || !cfg.SUPABASE_ANON_KEY;

  const deviceId = () => {
    try {
      let d = localStorage.getItem("mm_device");
      if (!d) { d = (crypto.randomUUID ? crypto.randomUUID() : String(Math.random()).slice(2)); localStorage.setItem("mm_device", d); }
      return d;
    } catch { return "no-storage"; }
  };

  // ---------- Supabase ----------
  async function rpc(fn, params = {}) {
    const headers = { "Content-Type": "application/json", apikey: cfg.SUPABASE_ANON_KEY };
    if (cfg.SUPABASE_ANON_KEY.startsWith("eyJ")) headers.Authorization = `Bearer ${cfg.SUPABASE_ANON_KEY}`;
    let res;
    try {
      res = await fetch(`${cfg.SUPABASE_URL.replace(/\/$/, "")}/rest/v1/rpc/${fn}`, { method: "POST", headers, body: JSON.stringify(params) });
    } catch { throw new Error("אין חיבור לשרת. בדקו את האינטרנט ונסו שוב."); }
    const text = await res.text();
    const body = text ? JSON.parse(text) : null;
    if (!res.ok) {
      const err = new Error((body && body.message) || `שגיאה ${res.status}`);
      err.hint = body && body.hint;
      throw err;
    }
    return body;
  }

  // אדמין: התחברות עם Supabase Auth (קישור למייל)
  let sb = null;
  const client = () => (sb ||= window.supabase.createClient(cfg.SUPABASE_URL, cfg.SUPABASE_ANON_KEY, {
    auth: { persistSession: true, autoRefreshToken: true, detectSessionInUrl: true, flowType: "implicit" },
  }));
  async function arpc(fn, params = {}) {
    const { data, error } = await client().rpc(fn, params);
    if (error) { const e = new Error(error.message); e.hint = error.hint; throw e; }
    return data;
  }

  const remote = {
    getActive: () => rpc("get_active_survey", { p_device: deviceId() }),
    submit: (id, answers) => rpc("submit_vote", { p_survey_id: id, p_answers: answers, p_device: deviceId() }),
    async session() { const { data } = await client().auth.getSession(); return data.session ? { email: data.session.user.email } : null; },
    async sendLink(email) {
      const { error } = await client().auth.signInWithOtp({ email, options: { emailRedirectTo: location.href.split("#")[0].split("?")[0] } });
      if (error) throw new Error(/rate/i.test(error.message) ? "נשלחו יותר מדי מיילים. חכו כמה דקות ונסו שוב." : error.message);
    },
    async logout() { await client().auth.signOut(); },
    checkAdmin: () => arpc("admin_login"),
    listSurveys: () => arpc("admin_list_surveys"),
    getSurvey: (id) => arpc("admin_get_survey", { p_survey_id: id }),
    saveSurvey: (s) => arpc("admin_save_survey", { p_survey: s }),
    setActive: (id, a) => arpc("admin_set_active", { p_survey_id: id, p_active: a }),
    deleteSurvey: (id) => arpc("admin_delete_survey", { p_survey_id: id }),
    deleteResponse: (id) => arpc("admin_delete_response", { p_response_id: id }),
  };

  // ---------- מצב הדגמה (localStorage) ----------
  const KEY = "mm_demo_db";
  const seed = () => ({
    nextId: 2, nextResp: 1, responses: [],
    surveys: [{
      id: 1, number: 1, title: "סקר הכיתה הגדול", description: "סקר קצר של 30 שניות. אנונימי לגמרי — בלי שמות.",
      is_active: true, strict_ip: true, show_results: true, created_at: new Date().toISOString(),
      questions: [
        { id: "q1", type: "choice", text: "איך היה השבוע שלכם?", required: true, options: ["🔥 מטורף", "🙂 בסדר גמור", "😴 משעמם", "😵 קשה"] },
        { id: "q2", type: "choice", text: "איזה שיעור היה הכי טוב השבוע?", required: true, options: ["מתמטיקה", "אנגלית", "היסטוריה", "ספורט"] },
        { id: "q3", type: "text", text: "משהו שתרצו להגיד לכיתה? (לא חובה)", required: false, options: [] },
      ],
    }],
  });
  const load = () => { try { const d = JSON.parse(localStorage.getItem(KEY)); if (d) return d; } catch {} return seed(); };
  const save = (d) => { try { localStorage.setItem(KEY, JSON.stringify(d)); } catch {} };
  const wait = (v) => new Promise((r) => setTimeout(() => r(v), 250));
  const DEMO_IP = "demo00";
  const SKEY = "mm_demo_session";
  const check = () => { try { if (localStorage.getItem(SKEY)) return; } catch {} const e = new Error("אין הרשאת ניהול לחשבון הזה"); e.hint = "not_admin"; throw e; };
  const results = (d, s) => {
    const rs = d.responses.filter((r) => r.survey_id === s.id);
    const counts = {};
    s.questions.filter((q) => q.type === "choice").forEach((q) => {
      counts[q.id] = {};
      rs.forEach((r) => { if (q.id in r.answers) { const v = String(r.answers[q.id]); counts[q.id][v] = (counts[q.id][v] || 0) + 1; } });
    });
    return { total: rs.length, counts };
  };
  const voted = (d, s) => d.responses.some((r) => r.survey_id === s.id && r.ip_hash === DEMO_IP && (s.strict_ip || r.device_id === deviceId()));

  const demo = {
    async getActive() {
      const d = load(); const s = d.surveys.filter((x) => x.is_active).sort((a, b) => b.number - a.number)[0];
      if (!s) return wait({ survey: null });
      const v = voted(d, s);
      const { id, number, title, description, questions, show_results } = s;
      return wait({ survey: { id, number, title, description, questions, show_results }, voted: v, results: v && s.show_results ? results(d, s) : null });
    },
    async submit(id, answers) {
      const d = load(); const s = d.surveys.find((x) => x.id === id && x.is_active);
      if (!s) throw new Error("הסקר הזה כבר לא פעיל");
      if (voted(d, s)) { const e = new Error("כבר הצבעת בסקר הזה"); e.hint = "already_voted"; throw e; }
      d.responses.push({ id: d.nextResp++, survey_id: id, ip_hash: DEMO_IP, device_id: deviceId(), answers, created_at: new Date().toISOString() });
      save(d);
      return wait({ ok: true, results: s.show_results ? results(d, s) : null });
    },
    async session() { try { const e = localStorage.getItem(SKEY); return e ? { email: e } : null; } catch { return null; } },
    async sendLink(email) { try { localStorage.setItem(SKEY, email); } catch {} return wait(null); },
    async logout() { try { localStorage.removeItem(SKEY); } catch {} },
    async checkAdmin() { check(); return wait(true); },
    async listSurveys() {
      const d = load(); check();
      return wait(d.surveys.slice().sort((a, b) => b.number - a.number).map((s) => ({
        id: s.id, number: s.number, title: s.title, is_active: s.is_active, strict_ip: s.strict_ip, show_results: s.show_results,
        created_at: s.created_at, question_count: s.questions.length, responses: d.responses.filter((r) => r.survey_id === s.id).length,
      })));
    },
    async getSurvey(id) {
      const d = load(); check(); const s = d.surveys.find((x) => x.id === id);
      return wait({ survey: s, responses: d.responses.filter((r) => r.survey_id === id).reverse().map((r) => ({ id: r.id, created_at: r.created_at, ip_tag: r.ip_hash.slice(0, 6), answers: r.answers })) });
    },
    async saveSurvey(s) {
      const d = load(); check();
      if (!s.id) {
        const id = d.nextId++;
        d.surveys.push({ ...s, id, number: s.number || Math.max(0, ...d.surveys.map((x) => x.number)) + 1, is_active: false, created_at: new Date().toISOString() });
        save(d); return wait(id);
      }
      const i = d.surveys.findIndex((x) => x.id === s.id); d.surveys[i] = { ...d.surveys[i], ...s, number: s.number || d.surveys[i].number };
      save(d); return wait(s.id);
    },
    async setActive(id, a) {
      const d = load(); check();
      d.surveys.forEach((s) => { if (s.id === id) s.is_active = a; else if (a) s.is_active = false; });
      save(d); return wait(null);
    },
    async deleteSurvey(id) { const d = load(); check(); d.surveys = d.surveys.filter((s) => s.id !== id); d.responses = d.responses.filter((r) => r.survey_id !== id); save(d); return wait(null); },
    async deleteResponse(id) { const d = load(); check(); d.responses = d.responses.filter((r) => r.id !== id); save(d); return wait(null); },
  };

  return { DEMO, ...(DEMO ? demo : remote) };
})();

// עזרים משותפים
window.esc = (s) => String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));

// גרף תוצאות לשאלת בחירה
window.renderBars = (q, counts = {}) => {
  const vals = q.options.map((_, i) => counts[String(i)] || 0);
  const sum = vals.reduce((a, b) => a + b, 0);
  const max = Math.max(...vals);
  return `<div class="bars">${q.options.map((o, i) => {
    const pct = sum ? Math.round((vals[i] / sum) * 100) : 0;
    return `<div class="bar ${vals[i] === max && max > 0 ? "top" : ""}">
      <div class="bar-fill" style="--w:${pct}%"></div>
      <span class="bar-label">${esc(o)}</span>
      <span class="bar-val">${pct}% <small>(${vals[i]})</small></span>
    </div>`;
  }).join("")}</div>`;
};
