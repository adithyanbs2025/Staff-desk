// Copies every finished day (bills, items, payments, purchases, logs) to the Google Sheet,
// then tells the database the day is backed up so the admin can archive it. Started by the admin's "Upload backup now" button.
// Uses only the public anon key plus a limited BACKUP_SECRET (read-only backup access). No master database key is used.
// Safe to run many times: it only copies days not yet marked copied, and replaces any half-written rows.
import { google } from "googleapis";

const need = k => { const v = process.env[k]; if (!v) throw new Error("Missing secret " + k); return v; };
const BASE = need("SUPABASE_URL").replace(/\/$/, ""), KEY = need("SUPABASE_ANON_KEY"), SECRET = need("BACKUP_SECRET");
const creds = JSON.parse(need("GOOGLE_SERVICE_ACCOUNT"));
const SHEET = need("GOOGLE_SHEET_ID");
const sheets = google.sheets({ version: "v4", auth: new google.auth.JWT({ email: creds.client_email, key: creds.private_key, scopes: ["https://www.googleapis.com/auth/spreadsheets"] }) });
const IST = 19800000;
const istTime = t => new Date(new Date(t).getTime() + IST).toISOString().slice(0, 19).replace("T", " ");
const num = v => (v === null || v === undefined ? "" : Number(v));

async function rpc(fn, args = {}) {
  const h = { apikey: KEY, "Content-Type": "application/json" }; if (KEY.startsWith("eyJ")) h.Authorization = "Bearer " + KEY;
  const r = await fetch(`${BASE}/rest/v1/rpc/${fn}`, { method: "POST", headers: h, body: JSON.stringify({ p_secret: SECRET, ...args }) });
  const j = await r.json().catch(() => null);
  if (!r.ok) throw new Error(`${fn}: ${(j && j.message) || r.status}`);
  return j;
}

const TABS = {
  "Daily": ["Day", "Bills", "Sales", "Cash received", "Online received", "Purchases", "Profit", "New pending balance", "Copied at (IST)", "Rounding"],
  "Bills": ["Day", "Bill no", "Created (IST)", "Uploaded (IST)", "Made offline", "Staff", "Method", "Total", "Paid", "Due at copy time", "Cash given", "Change returned", "Customer", "Rounding"],
  "Bill items": ["Day", "Bill no", "Item", "Unit price", "Qty", "Line total"],
  "Payments": ["Day", "Payment id", "Bill no", "Received (IST)", "Amount", "Method", "Kind", "Staff"],
  "Purchases": ["Day", "Purchase id", "Time (IST)", "Amount", "Note", "Added by", "Removed"],
  "Logs": ["Day", "Log id", "Time (IST)", "Level", "Who", "Action", "Detail"],
};

async function ensureTabs() {
  const meta = await sheets.spreadsheets.get({ spreadsheetId: SHEET });
  const have = Object.fromEntries(meta.data.sheets.map(s => [s.properties.title, s.properties.sheetId]));
  const add = Object.keys(TABS).filter(t => !(t in have));
  if (add.length) {
    const r = await sheets.spreadsheets.batchUpdate({ spreadsheetId: SHEET, requestBody: { requests: add.map(title => ({ addSheet: { properties: { title, gridProperties: { frozenRowCount: 1 } } } })) } });
    r.data.replies.forEach((x, i) => { have[add[i]] = x.addSheet.properties.sheetId; });
  }
  for (const [t, head] of Object.entries(TABS)) {
    const g = await sheets.spreadsheets.values.get({ spreadsheetId: SHEET, range: `'${t}'!A1:A1` });
    if (!g.data.values) await sheets.spreadsheets.values.update({ spreadsheetId: SHEET, range: `'${t}'!A1`, valueInputOption: "RAW", requestBody: { values: [head] } });
  }
  return have;
}
// Creates the "Dashboard" tab (Midnight theme) once. Delete the tab to rebuild it on the next run.
async function ensureDashboard(ids) {
  if ("Dashboard" in ids) return;
  const id = 777001;
  const rgb = h => ({ red: parseInt(h.slice(1, 3), 16) / 255, green: parseInt(h.slice(3, 5), 16) / 255, blue: parseInt(h.slice(5, 7), 16) / 255 });
  const BG = "#0F172A", CARD = "#1E293B", INK = "#F1F5F9", MUTE = "#A5B1C5", PANEL = "#F8FAFC", DARK = "#0F172A";
  const ACC = ["#38BDF8", "#FBBF24", "#34D399", "#F472B6"];
  const rg = (r1, r2, c1, c2) => ({ sheetId: id, startRowIndex: r1, endRowIndex: r2, startColumnIndex: c1, endColumnIndex: c2 });
  const fmt = (range, f, fields) => ({ repeatCell: { range, cell: { userEnteredFormat: f }, fields: "userEnteredFormat(" + fields + ")" } });
  const cell = v => ({ userEnteredValue: typeof v === "string" && v.startsWith("=") ? { formulaValue: v } : { stringValue: v } });
  const write = (row, col, rows) => ({ updateCells: { start: { sheetId: id, rowIndex: row, columnIndex: col }, rows: rows.map(r => ({ values: r.map(cell) })), fields: "userEnteredValue" } });
  const src = (sheetId, col, from) => ({ sourceRange: { sources: [{ sheetId, startRowIndex: from, startColumnIndex: col, endColumnIndex: col + 1 }] } });
  const place = (row, col, w, h) => ({ overlayPosition: { anchorCell: { sheetId: id, rowIndex: row, columnIndex: col }, widthPixels: w, heightPixels: h } });
  const title = t => ({ title: t, titleTextFormat: { bold: true, fontSize: 14, foregroundColorStyle: { rgbColor: rgb(DARK) } }, backgroundColorStyle: { rgbColor: rgb(PANEL) } });
  const pie = (t, col, from) => ({ ...title(t), pieChart: { legendPosition: "RIGHT_LEGEND", pieHole: 0.5, domain: src(id, col, from), series: src(id, col + 1, from) } });
  const kpis = [["TOTAL SALES", "=SUM(Daily!C:C)", "₹#,##0"], ["BILLS", "=SUM(Daily!B:B)", "#,##0"], ["PURCHASES", "=SUM(Daily!F:F)", "₹#,##0"], ["PROFIT", "=SUM(Daily!G:G)", "₹#,##0"]];
  const req = [
    { addSheet: { properties: { sheetId: id, title: "Dashboard", index: 0, tabColorStyle: { rgbColor: rgb(ACC[0]) }, gridProperties: { rowCount: 60, columnCount: 16, hideGridlines: true } } } },
    fmt(rg(0, 60, 0, 16), { backgroundColor: rgb(BG), textFormat: { foregroundColor: rgb(INK), fontFamily: "Roboto" }, verticalAlignment: "MIDDLE" }, "backgroundColor,textFormat,verticalAlignment"),
    fmt(rg(0, 2, 9, 16), { textFormat: { foregroundColor: rgb(MUTE), fontSize: 9 } }, "textFormat"),
    fmt(rg(3, 60, 9, 16), { textFormat: { foregroundColor: rgb(MUTE), fontSize: 9 } }, "textFormat"),
    { updateDimensionProperties: { range: { sheetId: id, dimension: "COLUMNS", startIndex: 0, endIndex: 8 }, properties: { pixelSize: 120 }, fields: "pixelSize" } },
    { updateDimensionProperties: { range: { sheetId: id, dimension: "COLUMNS", startIndex: 8, endIndex: 9 }, properties: { pixelSize: 30 }, fields: "pixelSize" } },
    { updateDimensionProperties: { range: { sheetId: id, dimension: "ROWS", startIndex: 0, endIndex: 1 }, properties: { pixelSize: 52 }, fields: "pixelSize" } },
    { updateDimensionProperties: { range: { sheetId: id, dimension: "ROWS", startIndex: 3, endIndex: 4 }, properties: { pixelSize: 48 }, fields: "pixelSize" } },
    { mergeCells: { range: rg(0, 1, 0, 8), mergeType: "MERGE_ALL" } },
    fmt(rg(0, 1, 0, 8), { backgroundColor: rgb(CARD), textFormat: { foregroundColor: rgb(INK), bold: true, fontSize: 20 }, padding: { left: 16 } }, "backgroundColor,textFormat,padding"),
    write(0, 0, [["Vayalorum Dashboard"]]),
    write(1, 0, [["Updated every night. Charts use all days copied so far."]]),
    fmt(rg(1, 2, 0, 8), { textFormat: { foregroundColor: rgb(MUTE), fontSize: 10 } }, "textFormat"),
    write(2, 9, [["CHART DATA"]]),
    write(3, 9, [["=QUERY('Bill items'!C:F,\"select C, sum(F) where C is not null group by C order by sum(F) desc label C 'Item', sum(F) 'Sales'\",1)"]]),
    write(3, 12, [["Payment", "Amount"], ["Cash", "=SUM(Daily!D:D)"], ["Online", "=SUM(Daily!E:E)"]]),
  ];
  kpis.forEach(([label, f, nf], i) => {
    const c = i * 2;
    req.push({ mergeCells: { range: rg(2, 3, c, c + 2), mergeType: "MERGE_ALL" } }, { mergeCells: { range: rg(3, 4, c, c + 2), mergeType: "MERGE_ALL" } },
      fmt(rg(2, 4, c, c + 2), { backgroundColor: rgb(CARD), horizontalAlignment: "CENTER" }, "backgroundColor,horizontalAlignment"),
      fmt(rg(2, 3, c, c + 2), { textFormat: { foregroundColor: rgb(MUTE), bold: true, fontSize: 10 } }, "textFormat"),
      fmt(rg(3, 4, c, c + 2), { textFormat: { foregroundColor: rgb(INK), bold: true, fontSize: 22 }, numberFormat: { type: "NUMBER", pattern: nf } }, "textFormat,numberFormat"),
      { updateBorders: { range: rg(2, 3, c, c + 2), top: { style: "SOLID_THICK", colorStyle: { rgbColor: rgb(ACC[i]) } } } },
      write(2, c, [[label]]), write(3, c, [[f]]));
  });
  try {
    await sheets.spreadsheets.batchUpdate({ spreadsheetId: SHEET, requestBody: { requests: [{ updateSpreadsheetProperties: { properties: { spreadsheetTheme: { primaryFontFamily: "Roboto", themeColors: [
      ["TEXT", "#0F172A"], ["BACKGROUND", "#FFFFFF"], ["ACCENT1", "#0EA5E9"], ["ACCENT2", "#F59E0B"], ["ACCENT3", "#10B981"], ["ACCENT4", "#EC4899"], ["ACCENT5", "#8B5CF6"], ["ACCENT6", "#64748B"], ["LINK", "#0284C7"]
    ].map(([colorType, h]) => ({ colorType, color: { rgbColor: rgb(h) } })) } }, fields: "spreadsheetTheme" } }] } });
  } catch (e) { console.log("Theme colours skipped:", e.message); }
  try {
    await sheets.spreadsheets.batchUpdate({ spreadsheetId: SHEET, requestBody: { requests: [
      ...req,
      { addChart: { chart: { spec: pie("Cash vs Online", 12, 4), position: place(5, 0, 470, 300) } } },
      { addChart: { chart: { spec: pie("Sales by item", 9, 4), position: place(5, 4, 470, 300) } } },
      { addChart: { chart: { spec: { ...title("Daily sales"), basicChart: { chartType: "COLUMN", legendPosition: "NO_LEGEND", headerCount: 1, domains: [{ domain: src(ids.Daily, 0, 0) }], series: [{ series: src(ids.Daily, 2, 0), colorStyle: { rgbColor: rgb("#0EA5E9") } }] } }, position: place(21, 0, 950, 280) } } },
    ] } });
  } catch (e) {
    try { await sheets.spreadsheets.batchUpdate({ spreadsheetId: SHEET, requestBody: { requests: [{ deleteSheet: { sheetId: id } }] } }); } catch { }
    throw e;
  }
}

async function dropDay(ids, tab, day) {
  const g = await sheets.spreadsheets.values.get({ spreadsheetId: SHEET, range: `'${tab}'!A:A` });
  const rows = (g.data.values || []).map((r, i) => (r[0] === day ? i : -1)).filter(i => i > 0).reverse();
  if (!rows.length) return;
  await sheets.spreadsheets.batchUpdate({ spreadsheetId: SHEET, requestBody: { requests: rows.map(i => ({ deleteDimension: { range: { sheetId: ids[tab], dimension: "ROWS", startIndex: i, endIndex: i + 1 } } })) } });
}
const put = (tab, rows) => rows.length ? sheets.spreadsheets.values.append({ spreadsheetId: SHEET, range: `'${tab}'!A1`, valueInputOption: "RAW", insertDataOption: "INSERT_ROWS", requestBody: { values: rows } }) : null;

async function copyDay(ids, { day, since }) {
  const { bills, payments: pays, purchases: buys, logs } = await rpc("backup_day", { p_day: day, p_since: since || null });
  const sales = bills.reduce((s, x) => s + +x.total, 0), pur = buys.filter(x => !x.removed_at).reduce((s, x) => s + +x.amount, 0);
  const cash = pays.filter(p => p.method === "cash").reduce((s, p) => s + +p.amount, 0), online = pays.filter(p => p.method === "online").reduce((s, p) => s + +p.amount, 0);
  if (!since) for (const t of Object.keys(TABS)) await dropDay(ids, t, day); // a day archived earlier only gets its new rows added
  await put("Bills", bills.map(x => [day, x.id, istTime(x.created_at), istTime(x.synced_at), x.client_time && new Date(x.synced_at) - new Date(x.client_time) > 120000 ? "yes" : "", x.staff_id, x.method, num(x.total), num(x.paid), num(x.due), num(x.cash_given), num(x.change_returned), x.customer_name || "", num(x.round_off)]));
  await put("Bill items", bills.flatMap(x => (x.items || []).map(i => [day, x.id, i.item_name, num(i.unit_price), i.per_grams ? `${i.qty} g` : i.qty, num(i.line_total)])));
  await put("Payments", pays.map(p => [day, p.id, p.bill_id, istTime(p.received_at), num(p.amount), p.method, p.kind, p.staff_id]));
  await put("Purchases", buys.map(p => [day, p.id, istTime(p.created_at), num(p.amount), p.note || "", p.admin_id, p.removed_at ? "removed " + istTime(p.removed_at) : ""]));
  await put("Logs", logs.map(l => [day, l.id, istTime(l.at), l.level, l.staff_id || "system", l.action, l.detail ? JSON.stringify(l.detail) : ""]));
  await put("Daily", [[day, bills.length, sales, cash, online, pur, sales - pur + bills.reduce((s, x) => s + +x.round_off, 0), bills.reduce((s, x) => s + +x.due, 0), istTime(Date.now()), bills.reduce((s, x) => s + +x.round_off, 0)]]); // written last = proof the day is complete
  await rpc("backup_mark", { p_day: day, p_bills: bills.length, p_purchases: buys.length });
  console.log(`Copied ${day}: ${bills.length} bills, ${buys.length} purchases, ${logs.length} log lines`);
}

try {
  const days = await rpc("backup_days");
  const ids = await ensureTabs();
  await ensureDashboard(ids);
  if (!days.length) { console.log("Nothing to copy."); await rpc("backup_finished", { p_copied: 0 }); process.exit(0); }
  for (const d of days) await copyDay(ids, d);
  await rpc("backup_finished", { p_copied: days.length });
} catch (e) {
  console.error(e);
  await rpc("backup_fail", { p_message: String(e.message || e), p_halt: process.env.HALT_ON_FAIL === "true" }).catch(() => {});
  process.exit(1);
}
