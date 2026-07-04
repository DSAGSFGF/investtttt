const CONFIG_KEY = "galma_supabase_config";
const PLAYER_KEY = "galma_player_id";
const DEVICE_KEY = "galma_device_key";
const DEPLOYED_SUPABASE_URL = "";
const DEPLOYED_SUPABASE_ANON_KEY = "";

let supabaseClient = null;
let playerId = localStorage.getItem(PLAYER_KEY);
let profile = null;
let stocks = [];
let holdings = [];
let news = [];
let rankings = [];
let mode = "buy";
let marketTimer = null;

const $ = (id) => document.getElementById(id);
const money = (value) => `${Math.round(Number(value || 0)).toLocaleString("ko-KR")}원`;
const cash = (value) => `${Math.round(Number(value || 0)).toLocaleString("ko-KR")}캐시`;

function loadConfig() {
  if (DEPLOYED_SUPABASE_URL && DEPLOYED_SUPABASE_ANON_KEY) {
    return { url: DEPLOYED_SUPABASE_URL, key: DEPLOYED_SUPABASE_ANON_KEY, locked: true };
  }

  try {
    return JSON.parse(localStorage.getItem(CONFIG_KEY) || "{}");
  } catch {
    return {};
  }
}

function saveConfig(config) {
  localStorage.setItem(CONFIG_KEY, JSON.stringify(config));
}

function initSupabase() {
  const config = loadConfig();
  $("supabaseUrl").value = config.url || "";
  $("supabaseKey").value = config.key || "";
  $("setupPanel").classList.toggle("hidden", Boolean(config.locked));

  if (!config.url || !config.key || !window.supabase) return false;
  supabaseClient = window.supabase.createClient(config.url, config.key);
  return true;
}

function showConfig(force = false) {
  const configured = Boolean(supabaseClient);
  const locked = Boolean(loadConfig().locked);
  $("setupPanel").classList.toggle("hidden", locked || (configured && !force));
  $("loginPanel").classList.toggle("hidden", !configured || Boolean(profile));
  $("dashboard").classList.toggle("hidden", !configured || !profile);
}

async function getDeviceKey() {
  const existing = localStorage.getItem(DEVICE_KEY);
  if (existing) return existing;

  const raw = [
    navigator.userAgent,
    navigator.language,
    screen.width,
    screen.height,
    screen.colorDepth,
    Intl.DateTimeFormat().resolvedOptions().timeZone,
  ].join("|");
  const bytes = new TextEncoder().encode(raw);
  const digest = await crypto.subtle.digest("SHA-256", bytes);
  const key = Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, "0")).join("");
  localStorage.setItem(DEVICE_KEY, key);
  return key;
}

async function refreshPlayer() {
  if (!supabaseClient || !playerId) {
    showConfig(false);
    return;
  }

  const { data, error } = await supabaseClient.rpc("get_player", { p_user_id: playerId });
  if (error || !data || !data.length) {
    localStorage.removeItem(PLAYER_KEY);
    playerId = null;
    profile = null;
  } else {
    profile = data[0];
  }

  $("sessionName").textContent = profile?.nickname || "";
  $("logoutBtn").classList.toggle("hidden", !profile);
  showConfig(false);
  if (profile) await loadAll();
}

async function login() {
  const nickname = $("nicknameInput").value.trim();
  if (!nickname) return;

  const signupKey = await getDeviceKey();
  const { data, error } = await supabaseClient.rpc("enter_player", {
    p_nickname: nickname,
    p_signup_key: signupKey,
  });

  if (error) {
    $("loginMessage").textContent = error.message;
    return;
  }

  playerId = data;
  localStorage.setItem(PLAYER_KEY, playerId);
  $("loginMessage").textContent = "";
  await refreshPlayer();
}

function logout() {
  localStorage.removeItem(PLAYER_KEY);
  playerId = null;
  profile = null;
  $("sessionName").textContent = "";
  $("logoutBtn").classList.add("hidden");
  showConfig(false);
}

async function loadAll() {
  const [stockRes, holdingRes, newsRes, rankRes] = await Promise.all([
    supabaseClient.from("stocks").select("*").order("symbol"),
    supabaseClient.rpc("get_holdings", { p_user_id: playerId }),
    supabaseClient.from("news").select("*, stocks(symbol, name)").order("created_at", { ascending: false }).limit(80),
    supabaseClient.rpc("get_money_top10"),
  ]);

  if (stockRes.error) return setTradeMessage(stockRes.error.message);
  stocks = stockRes.data || [];
  holdings = holdingRes.data || [];
  news = newsRes.data || [];
  rankings = rankRes.data || [];
  render();
}

async function tickMarket() {
  if (!supabaseClient) return;
  await supabaseClient.rpc("market_tick");
  if (profile) await refreshPlayer();
}

function startMarketTimer() {
  if (marketTimer) clearInterval(marketTimer);
  marketTimer = setInterval(tickMarket, 5000);
}

function render() {
  renderSummary();
  renderStocks();
  renderHoldings();
  renderNews();
  renderRankings();
  $("adminPanel").classList.toggle("hidden", profile?.role !== "admin");
}

function renderSummary() {
  const stockValue = holdings.reduce((sum, item) => {
    return sum + Number(item.quantity) * Number(item.current_price || 0);
  }, 0);
  $("moneyValue").textContent = money(profile?.money);
  $("cashValue").textContent = cash(profile?.cash);
  $("assetValue").textContent = money(Number(profile?.money || 0) + stockValue);
}

function renderStocks() {
  const query = $("stockSearch").value.trim().toLowerCase();
  const activeStocks = stocks.filter((stock) => stock.status === "active");
  const filtered = activeStocks.filter((stock) => {
    return !query || stock.symbol.toLowerCase().includes(query) || stock.name.toLowerCase().includes(query);
  });

  $("stockSelect").innerHTML = activeStocks
    .map((stock) => `<option value="${stock.id}">${stock.symbol} · ${stock.name} · ${money(stock.current_price)}</option>`)
    .join("");

  $("stockList").innerHTML = filtered
    .map((stock) => {
      const change = Number(stock.day_change || 0);
      const changeClass = change >= 0 ? "positive" : "negative";
      return `
        <div class="stock-row" data-stock-id="${stock.id}">
          <div>
            <div class="stock-name">${stock.name}</div>
            <div class="stock-symbol">${stock.symbol} · 거래 가능</div>
          </div>
          <div class="price">
            <div>${money(stock.current_price)}</div>
            <div class="${changeClass}">${change >= 0 ? "+" : ""}${change.toFixed(2)}%</div>
          </div>
        </div>`;
    })
    .join("");
}

function renderHoldings() {
  if (!holdings.length) {
    $("holdingList").innerHTML = `<div class="list-row">아직 보유 종목이 없습니다.</div>`;
    return;
  }

  $("holdingList").innerHTML = holdings
    .map((item) => `
      <div class="list-row">
        <strong>${item.symbol || "?"} · ${item.name || "상장폐지 종목"}</strong>
        <div class="meta">수량 ${Number(item.quantity).toLocaleString("ko-KR")}주 · 평균 ${money(item.avg_price)}</div>
      </div>`)
    .join("");
}

function renderNews() {
  $("newsList").innerHTML = news
    .map((item) => {
      const stockText = item.stocks ? `${item.stocks.symbol} · ${item.stocks.name}` : "시장 전체";
      const impact = Number(item.impact || 0);
      return `
        <div class="news-item">
          <strong>${item.title}</strong>
          <p>${item.body}</p>
          <div class="meta">${stockText} · 영향 ${impact >= 0 ? "+" : ""}${(impact * 100).toFixed(1)}% · ${new Date(item.created_at).toLocaleString("ko-KR")}</div>
        </div>`;
    })
    .join("");
}

function renderRankings() {
  $("rankList").innerHTML = rankings
    .map((row, index) => `
      <div class="list-row">
        <strong>${index + 1}. ${row.nickname}</strong>
        <div class="meta">${money(row.money)}</div>
      </div>`)
    .join("");
}

function setTradeMessage(text) {
  $("tradeMessage").textContent = text || "";
}

async function trade() {
  const stockId = $("stockSelect").value;
  const quantity = Number($("quantityInput").value);
  if (!stockId || !quantity || quantity <= 0) return;

  const { error } = await supabaseClient.rpc("trade_stock", {
    p_user_id: playerId,
    p_stock_id: stockId,
    p_quantity: quantity,
    p_side: mode,
  });
  setTradeMessage(error ? error.message : "주문이 체결되었습니다.");
  await refreshPlayer();
}

async function exchangeCash() {
  const won = Number($("cashWonInput").value);
  const { error } = await supabaseClient.rpc("exchange_cash", { p_user_id: playerId, p_won: won });
  setTradeMessage(error ? error.message : "캐시 교환이 완료되었습니다.");
  await refreshPlayer();
}

async function adminAdjust() {
  const { data, error } = await supabaseClient.rpc("admin_adjust_user", {
    p_admin_id: playerId,
    p_nickname: $("adminNickname").value.trim(),
    p_money_delta: Number($("adminMoneyDelta").value || 0),
    p_cash_delta: Number($("adminCashDelta").value || 0),
  });
  $("adminMessage").textContent = error ? error.message : `적용 완료: ${data?.[0]?.nickname || ""}`;
  await refreshPlayer();
}

async function scheduleListing() {
  const { error } = await supabaseClient.rpc("admin_schedule_listing", {
    p_admin_id: playerId,
    p_symbol: $("listingSymbol").value.trim().toUpperCase(),
    p_name: $("listingName").value.trim(),
    p_initial_price: Number($("listingPrice").value || 0),
  });
  $("adminMessage").textContent = error ? error.message : "상장 뉴스가 등록되었습니다. 12시간 후 거래가 열립니다.";
  await loadAll();
}

async function delist() {
  const { error } = await supabaseClient.rpc("admin_delist_stock", {
    p_admin_id: playerId,
    p_symbol: $("delistSymbol").value.trim().toUpperCase(),
  });
  $("adminMessage").textContent = error ? error.message : "상장폐지 처리되었습니다.";
  await loadAll();
}

function wireEvents() {
  $("saveConfigBtn").addEventListener("click", () => {
    saveConfig({ url: $("supabaseUrl").value.trim(), key: $("supabaseKey").value.trim() });
    initSupabase();
    showConfig(false);
    refreshPlayer();
    startMarketTimer();
  });
  $("configBtn").addEventListener("click", () => showConfig(!$("setupPanel").classList.contains("hidden")));
  $("loginBtn").addEventListener("click", login);
  $("nicknameInput").addEventListener("keydown", (event) => {
    if (event.key === "Enter") login();
  });
  $("logoutBtn").addEventListener("click", logout);
  $("buyMode").addEventListener("click", () => setMode("buy"));
  $("sellMode").addEventListener("click", () => setMode("sell"));
  $("tradeBtn").addEventListener("click", trade);
  $("exchangeBtn").addEventListener("click", exchangeCash);
  $("stockSearch").addEventListener("input", renderStocks);
  $("adminAdjustBtn").addEventListener("click", adminAdjust);
  $("listingBtn").addEventListener("click", scheduleListing);
  $("delistBtn").addEventListener("click", delist);
}

function setMode(nextMode) {
  mode = nextMode;
  $("buyMode").classList.toggle("active", mode === "buy");
  $("sellMode").classList.toggle("active", mode === "sell");
}

function subscribeRealtime() {
  if (!supabaseClient) return;
  supabaseClient
    .channel("galma-live")
    .on("postgres_changes", { event: "*", schema: "public", table: "stocks" }, loadAll)
    .on("postgres_changes", { event: "*", schema: "public", table: "news" }, loadAll)
    .on("postgres_changes", { event: "*", schema: "public", table: "profiles" }, refreshPlayer)
    .subscribe();
}

wireEvents();
if (initSupabase()) {
  subscribeRealtime();
  refreshPlayer();
  startMarketTimer();
} else {
  showConfig(true);
}
