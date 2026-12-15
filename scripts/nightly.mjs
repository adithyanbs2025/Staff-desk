// Copies every finished day (bills, items, payments, purchases, logs) to the Google Sheet,
// then tells the database the day is backed up so the admin can approve clearing it.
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
  "Daily": ["Day", "Bills", "Sales", "Cash received", "Online received", "Purchases", "Profit", "New pending balance", "Copied at (IST)"],
  "Bills": ["Day", "Bill no", "Created (IST)", "Uploaded (IST)", "Made offline", "Staff", "Method", "Total", "Paid", "Due at copy time", "Cash given", "Change returned", "Customer"],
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
// Creates the "Dashboard" tab (totals + charts) once. Delete the tab to rebuild it on the next run.
async function ensureDashboard(ids) {
  if ("Dashboard" in ids) return;
  const id = 777001;
  const cell = v => ({ userEnteredValue: typeof v === "string" && v.startsWith("=") ? { formulaValue: v } : { stringValue: v } });
  const write = (row, col, rows) => ({ updateCells: { start: { sheetId: id, rowIndex: row, columnIndex: col }, rows: rows.map(r => ({ values: r.map(cell) })), fields: "userEnteredValue" } });
  const range = (sheetId, col, from) => ({ sourceRange: { sources: [{ sheetId, startRowIndex: from, startColumnIndex: col, endColumnIndex: col + 1 }] } });
  const chart = (row, spec) => ({ addChart: { chart: { spec, position: { overlayPosition: { anchorCell: { sheetId: id, rowIndex: row, columnIndex: 6 }, widthPixels: 520, heightPixels: 320 } } } } });
  const pie = (title, labelCol, valueCol, from) => ({ title, pieChart: { legendPosition: "RIGHT_LEGEND", pieHole: 0.4, domain: range(id, labelCol, from), series: range(id, valueCol, from) } });
  await sheets.spreadsheets.batchUpdate({ spreadsheetId: SHEET, requestBody: { requests: [
    { addSheet: { properties: { sheetId: id, title: "Dashboard", index: 0 } } },
    write(0, 0, [["Vayalorum Dashboard"]]),
    write(2, 0, [["Total sales", "=SUM(Daily!C:C)"], ["Bills", "=SUM(Daily!B:B)"], ["Purchases", "=SUM(Daily!F:F)"], ["Profit", "=SUM(Daily!G:G)"]]),
    write(8, 0, [["Payment", "Amount"], ["Cash", "=SUM(Daily!D:D)"], ["Online", "=SUM(Daily!E:E)"]]),
    write(2, 3, [["=QUERY('Bill items'!C:F,\"select C, sum(F) where C is not null group by C order by sum(F) desc label C 'Item', sum(F) 'Sales'\",1)"]]),
    { repeatCell: { range: { sheetId: id, startRowIndex: 0, endRowIndex: 1 }, cell: { userEnteredFormat: { textFormat: { bold: true, fontSize: 16 } } }, fields: "userEnteredFormat.textFormat" } },
    { updateDimensionProperties: { range: { sheetId: id, dimension: "COLUMNS", startIndex: 0, endIndex: 5 }, properties: { pixelSize: 120 }, fields: "pixelSize" } },
    chart(0, pie("Cash vs Online", 0, 1, 9)),
    chart(17, pie("Sales by item", 3, 4, 3)),
    chart(34, { title: "Daily sales", basicChart: { chartType: "COLUMN", headerCount: 1, domains: [{ domain: range(ids.Daily, 0, 0) }], series: [{ series: range(ids.Daily, 2, 0) }] } }),
  ] } });
}
async function dropDay(ids, tab, day) {
  const g = await sheets.spreadsheets.values.get({ spreadsheetId: SHEET, range: `'${tab}'!A:A` });
  const rows = (g.data.values || []).map((r, i) => (r[0] === day ? i : -1)).filter(i => i > 0).reverse();
  if (!rows.length) return;
  await sheets.spreadsheets.batchUpdate({ spreadsheetId: SHEET, requestBody: { requests: rows.map(i => ({ deleteDimension: { range: { sheetId: ids[tab], dimension: "ROWS", startIndex: i, endIndex: i + 1 } } })) } });
}
const put = (tab, rows) => rows.length ? sheets.spreadsheets.values.append({ spreadsheetId: SHEET, range: `'${tab}'!A1`, valueInputOption: "RAW", insertDataOption: "INSERT_ROWS", requestBody: { values: rows } }) : null;

async function copyDay(ids, day) {
  const { bills, payments: pays, purchases: buys, logs } = await rpc("backup_day", { p_day: day });
  const sales = bills.reduce((s, x) => s + +x.total, 0), pur = buys.filter(x => !x.removed_at).reduce((s, x) => s + +x.amount, 0);
  const cash = pays.filter(p => p.method === "cash").reduce((s, p) => s + +p.amount, 0), online = pays.filter(p => p.method === "online").reduce((s, p) => s + +p.amount, 0);
  for (const t of Object.keys(TABS)) await dropDay(ids, t, day);
  await put("Bills", bills.map(x => [day, x.id, istTime(x.created_at), istTime(x.synced_at), x.client_time && new Date(x.synced_at) - new Date(x.client_time) > 120000 ? "yes" : "", x.staff_id, x.method, num(x.total), num(x.paid), num(x.due), num(x.cash_given), num(x.change_returned), x.customer_name || ""]));
  await put("Bill items", bills.flatMap(x => (x.items || []).map(i => [day, x.id, i.item_name, num(i.unit_price), i.per_grams ? `${i.qty} g` : i.qty, num(i.line_total)])));
  await put("Payments", pays.map(p => [day, p.id, p.bill_id, istTime(p.received_at), num(p.amount), p.method, p.kind, p.staff_id]));
  await put("Purchases", buys.map(p => [day, p.id, istTime(p.created_at), num(p.amount), p.note || "", p.admin_id, p.removed_at ? "removed " + istTime(p.removed_at) : ""]));
  await put("Logs", logs.map(l => [day, l.id, istTime(l.at), l.level, l.staff_id || "system", l.action, l.detail ? JSON.stringify(l.detail) : ""]));
  await put("Daily", [[day, bills.length, sales, cash, online, pur, sales - pur, bills.reduce((s, x) => s + +x.due, 0), istTime(Date.now())]]); // written last = proof the day is complete
  await rpc("backup_mark", { p_day: day, p_bills: bills.length, p_purchases: buys.length });
  console.log(`Copied ${day}: ${bills.length} bills, ${buys.length} purchases, ${logs.length} log lines`);
}

try {
  const days = await rpc("backup_days");
  const ids = await ensureTabs();
  await ensureDashboard(ids);
  if (!days.length) { console.log("Nothing to copy."); process.exit(0); }
  for (const d of days) await copyDay(ids, d);
} catch (e) {
  console.error(e);
  await rpc("backup_fail", { p_message: String(e.message || e), p_halt: process.env.HALT_ON_FAIL === "true" }).catch(() => {});
  process.exit(1);
}
