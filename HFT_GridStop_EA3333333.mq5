//+------------------------------------------------------------------+
//|                                           HFT_GridStop_EA.mq5     |
//|  Fixed-interval stop-order ladder + tight trailing stop (MT5).   |
//|                                                                   |
//|  How it works:                                                    |
//|   - Price levels sit on a FIXED grid (every GridStep points).     |
//|   - BuyStops wait on the next N grid levels above Ask,            |
//|     SellStops on the next N grid levels below Bid.                |
//|   - Orders do NOT chase price; the ladder simply re-centres as    |
//|     price crosses grid levels (far orders removed, new ones added)|
//|   - A filled order gets an initial SL, then a tight trailing SL.  |
//|   - When the market reverses, the trail closes the buy and the    |
//|     price runs straight into the waiting SellStops -> reverse     |
//|     entry. And vice versa.                                        |
//|   - Optional stop-and-reverse: a fill closes opposite positions.  |
//+------------------------------------------------------------------+
#property copyright "Denis"
#property version   "3.31"
#property description "HFT grid stop-order ladder with trailing stop (US30)"

#include <Trade/Trade.mqh>

//--- US30 with 2 digits: 100 points = 1.00 index point = $1 per 1 lot
input group "=== Grid ==="
input int    InpGridStep         = 100;     // Distance between grid levels (points)
input int    InpGridOffset       = 0;       // Shift grid levels by N points (0..GridStep-1)
input int    InpLevelsEachSide   = 3;       // Stop orders kept on each side
input int    InpMinGapFromPrice  = 30;      // Never place closer than this to price (points)

input group "=== Sync reverse ==="
input bool   InpSyncReverse      = true;    // Opposite stop order = position's SL (trails with it)
input bool   InpLadderWhenFlat   = true;    // When flat: ladder both sides (false = 1 level each side)

input group "=== Positions ==="
input double InpLots             = 1.0;     // Fixed lots (0 = use Risk %)
input double InpRiskPercent      = 0.0;     // Risk % per trade (only if Lots = 0)
input int    InpStopLoss         = 0;       // Initial SL (points). 0 = AUTO: live spread + buffer
input int    InpStopBuffer       = 40;      // Buffer added to spread for AUTO SL (points)
input int    InpTakeProfit       = 0;       // TP (points, 0 = trail only)
input int    InpMaxBuys          = 2;       // Max open BUY positions
input int    InpMaxSells         = 2;       // Max open SELL positions
input bool   InpStopAndReverse   = false;   // A new fill closes opposite positions

input group "=== Trailing ==="
input bool   InpTrailFromEntry   = true;    // Trail from the first tick (ignore TrailStart)
input int    InpTrailStart       = 0;       // Profit before trailing starts (points, if above = false)
input int    InpTrailDistance    = 0;       // Trail distance behind Bid/Ask (points). 0 = AUTO = StopBuffer
input int    InpTrailStep        = 5;       // Min SL improvement per modify (points)

input group "=== Spike handling ==="
input bool   InpAsyncTrail       = true;    // Send trail/close requests without waiting for the server
input bool   InpUseTickHistory   = true;    // Read ALL ticks (CopyTicks) so the true spike peak is never missed
input bool   InpVirtualStop      = true;    // If price retraces past the trail before the SL is updated -> close at market
input bool   InpReverseOnVirtual = true;    // After a virtual close, open the reverse trade at market (sync mode)
input int    InpNormalSpread     = 0;       // Typical spread (points). Spread above this widens the trail (0 = off)
input int    InpTimerMs          = 25;      // Extra trailing check every N ms (0 = off)
input int    InpResendMs         = 150;     // Don't resend the same request within N ms

input group "=== Filters ==="
input int    InpMaxSpread        = 150;     // Max spread (points, 0 = off)
input bool   InpUseSession       = true;    // Trade only inside session
input string InpSessionStart     = "16:30"; // Session start (SERVER time HH:MM)
input string InpSessionEnd       = "16:40"; // Session end (SERVER time HH:MM)
input bool   InpCloseOutside     = true;    // Close positions when session ends
input int    InpMaxTradesPerDay  = 300;     // Max entries per day (0 = off)
input int    InpGridUpdateMs     = 100;     // Min ms between ladder rebuilds
input int    InpMinActivityRange = 0;       // Fresh ladder only if Bid range over the window >= N points (0 = off)
input int    InpActivitySecs     = 60;      // Activity window (seconds)

input group "=== Equity protection ==="
input double InpDailyTargetPct   = 0.0;     // Stop for the day at +X% (0 = off)
input double InpDailyLossPct     = 4.0;     // Stop for the day at -X% (0 = off)
input double InpMaxDrawdownPct   = 8.0;     // Hard stop at -X% from start balance (0 = off)
input bool   InpCloseOnLock      = true;    // Close positions when a lock triggers

input group "=== General ==="
input ulong  InpMagic            = 880088;  // Magic number
input int    InpSlippage         = 10;      // Max deviation (points)
input string InpComment          = "HFT_Grid";
input bool   InpDeleteOnDeinit   = true;    // Delete pendings when EA is removed

//--- globals
CTrade   trade;
CTrade   tradeFast;   // async instance for trailing / emergency closes

struct TrailState
{
   ulong  ticket;
   bool   isBuy;
   double peak;      // best Bid (buy) / best Ask (sell) since entry
   long   lastMsc;   // last tick time processed
   double sentSL;    // last SL sent (may not be confirmed yet)
   ulong  sentMs;
   bool   closing;
};
TrailState g_ts[];
double   g_point, g_tickSize, g_step;
int      g_digits;
int      g_sessStartMin, g_sessEndMin;
datetime g_dayStart       = 0;
double   g_dayStartEquity = 0;
double   g_initBalance    = 0;
int      g_tradesToday    = 0;
bool     g_dayLocked      = false;
bool     g_hardLocked     = false;
ulong    g_lastGridMs     = 0;
string   g_gvPrefix;

//+------------------------------------------------------------------+
int OnInit()
{
   g_point    = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   g_tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   g_digits   = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   if(g_tickSize <= 0) g_tickSize = g_point;
   g_step = InpGridStep * g_point;

   if(InpGridStep <= 0 || InpLevelsEachSide <= 0)
   { Print("GridStep and LevelsEachSide must be > 0"); return INIT_PARAMETERS_INCORRECT; }
   if(!ParseHHMM(InpSessionStart, g_sessStartMin) || !ParseHHMM(InpSessionEnd, g_sessEndMin))
   { Print("Invalid session time. Use HH:MM"); return INIT_PARAMETERS_INCORRECT; }
   if(InpLots <= 0 && InpRiskPercent <= 0)
   { Print("Set Lots > 0 or Risk % > 0"); return INIT_PARAMETERS_INCORRECT; }

   trade.SetExpertMagicNumber(InpMagic);
   trade.SetDeviationInPoints(InpSlippage);
   trade.SetTypeFillingBySymbol(_Symbol);
   trade.SetAsyncMode(false);
   tradeFast.SetExpertMagicNumber(InpMagic);
   tradeFast.SetDeviationInPoints(InpSlippage);
   tradeFast.SetTypeFillingBySymbol(_Symbol);
   tradeFast.SetAsyncMode(InpAsyncTrail);
   if(InpTimerMs > 0) EventSetMillisecondTimer(InpTimerMs);

   g_gvPrefix = "HFTG_" + (string)InpMagic + "_" + _Symbol + "_";
   string gvInit = g_gvPrefix + "init";
   if(GlobalVariableCheck(gvInit)) g_initBalance = GlobalVariableGet(gvInit);
   else { g_initBalance = AccountInfoDouble(ACCOUNT_BALANCE); GlobalVariableSet(gvInit, g_initBalance); }

   CheckDayRollover(true);
   RecordSettings();
   return INIT_SUCCEEDED;
}

void OnTimer()
{
   if(CountPositions(-1) > 0) ManageTrailing();
}

void OnDeinit(const int reason)
{
   EventKillTimer();
   if(InpDeleteOnDeinit) DeleteOrders(-1);
   Comment("");
}

//+------------------------------------------------------------------+
void OnTick()
{
   CheckDayRollover(false);
   CheckEquityGuards();

   if(g_dayLocked || g_hardLocked)
   {
      DeleteOrders(-1);
      if(InpCloseOnLock) ClosePositions(-1);
      UpdatePanel();
      return;
   }

   ManageTrailing();   // always trail, even outside session

   bool inSession = InSession();
   if(!inSession)
   {
      DeleteOrders(-1);
      if(InpCloseOutside) ClosePositions(-1);
      UpdatePanel();
      return;
   }

   bool tradesLeft = (InpMaxTradesPerDay == 0 || g_tradesToday < InpMaxTradesPerDay);

   if(InpSyncReverse)
   {
      ManageSync(SpreadOK() && tradesLeft);
      UpdatePanel();
      return;
   }

   if(!SpreadOK() || !tradesLeft)
   {
      DeleteOrders(-1);       // no fresh entries on wide spread / cap reached
      UpdatePanel();
      return;
   }

   if(GetTickCount64() - g_lastGridMs >= (ulong)InpGridUpdateMs)
   {
      if(!MarketActive()) { DeleteOrders(-1); g_lastGridMs = GetTickCount64(); UpdatePanel(); return; }
      MaintainLadder(true);
      MaintainLadder(false);
      g_lastGridMs = GetTickCount64();
   }
   UpdatePanel();
}

//+------------------------------------------------------------------+
//| Fill handling: trade counter + optional stop-and-reverse         |
//+------------------------------------------------------------------+
void OnTradeTransaction(const MqlTradeTransaction &trans,
                        const MqlTradeRequest &request,
                        const MqlTradeResult &result)
{
   if(trans.type != TRADE_TRANSACTION_DEAL_ADD) return;
   if(!HistoryDealSelect(trans.deal)) return;
   if((ulong)HistoryDealGetInteger(trans.deal, DEAL_MAGIC) != InpMagic) return;
   if(HistoryDealGetString(trans.deal, DEAL_SYMBOL) != _Symbol) return;
   if(HistoryDealGetInteger(trans.deal, DEAL_ENTRY) != DEAL_ENTRY_IN) return;

   g_tradesToday++;
   ManageTrailing();   // start tracking the new position on the fill itself
   if(InpStopAndReverse)
   {
      long dtype = HistoryDealGetInteger(trans.deal, DEAL_TYPE);
      if(dtype == DEAL_TYPE_BUY)  ClosePositions(POSITION_TYPE_SELL);
      if(dtype == DEAL_TYPE_SELL) ClosePositions(POSITION_TYPE_BUY);
   }
   g_lastGridMs = 0;   // rebuild ladder on next tick
}

//+------------------------------------------------------------------+
//| Sync reverse mode                                                |
//|  Flat      -> BuyStop(s) above / SellStop(s) below on the grid.  |
//|  In a BUY  -> exactly one SellStop sitting ON the buy's SL.      |
//|  In a SELL -> exactly one BuyStop sitting ON the sell's SL.      |
//|  The mirror order is moved every time the trailing SL moves, so  |
//|  the stop-out and the reverse entry happen at the same price.    |
//+------------------------------------------------------------------+
void ManageSync(bool canOpenFresh)
{
   int buys  = CountPositions(POSITION_TYPE_BUY);
   int sells = CountPositions(POSITION_TYPE_SELL);

   if(buys == 0 && sells == 0)
   {
      if(!canOpenFresh) { DeleteOrders(-1); return; }
      if(GetTickCount64() - g_lastGridMs < (ulong)InpGridUpdateMs) return;
      if(!MarketActive()) { DeleteOrders(-1); g_lastGridMs = GetTickCount64(); return; }
      MaintainLadder(true);
      MaintainLadder(false);
      g_lastGridMs = GetTickCount64();
      return;
   }

   if(buys > 0 && sells > 0) return;   // transitional moment; trailing handles exits

   bool inBuy = (buys > 0);
   // no pyramiding on the same side while in a trade
   DeleteOrders(inBuy ? ORDER_TYPE_BUY_STOP : ORDER_TYPE_SELL_STOP);

   double sl = CurrentPositionSL(inBuy ? POSITION_TYPE_BUY : POSITION_TYPE_SELL);
   if(sl <= 0) return;   // SL not set yet (or StopLoss = 0): nothing to mirror

   SyncMirrorOrder(!inBuy, sl);
}

// Tightest SL among our positions on one side (highest for buys, lowest for sells)
double CurrentPositionSL(ENUM_POSITION_TYPE type)
{
   double best = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(PositionGetTicket(i) == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if((ulong)PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
      if(PositionGetInteger(POSITION_TYPE) != type) continue;
      double sl = PositionGetDouble(POSITION_SL);
      if(sl <= 0) continue;
      if(best == 0) best = sl;
      else best = (type == POSITION_TYPE_BUY) ? MathMax(best, sl) : MathMin(best, sl);
   }
   return best;
}

// Keep exactly one mirror stop order at 'price'
void SyncMirrorOrder(bool isBuyStop, double price)
{
   ENUM_ORDER_TYPE otype = isBuyStop ? ORDER_TYPE_BUY_STOP : ORDER_TYPE_SELL_STOP;
   price = NormPrice(price);

   MqlTick tick;
   if(!SymbolInfoTick(_Symbol, tick)) return;
   double minDist = MinStopDistance();
   // a stop order must stay beyond price by the stops level, same rule as the SL itself
   if(isBuyStop  && price - tick.ask <= minDist) return;
   if(!isBuyStop && tick.bid - price <= minDist) return;

   double sl = 0, tp = 0;
   CalcStops(isBuyStop, price, sl, tp);

   ulong keep = 0;
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong t = OrderGetTicket(i);
      if(t == 0 || !IsOurOrder(otype)) continue;
      if(keep == 0) keep = t;
      else CheckResult(trade.OrderDelete(t), "Delete extra mirror");
   }

   if(keep == 0)
   {
      double lots = CalcLots();
      if(lots <= 0) return;
      bool ok = isBuyStop
         ? trade.BuyStop (lots, price, _Symbol, sl, tp, ORDER_TIME_GTC, 0, InpComment + "_rev")
         : trade.SellStop(lots, price, _Symbol, sl, tp, ORDER_TIME_GTC, 0, InpComment + "_rev");
      CheckResult(ok, isBuyStop ? "Mirror BuyStop" : "Mirror SellStop");
      return;
   }

   if(!OrderSelect(keep)) return;
   double cur = OrderGetDouble(ORDER_PRICE_OPEN);
   if(MathAbs(cur - price) < g_tickSize * 0.5) return;   // already in sync

   CheckResult(trade.OrderModify(keep, price, sl, tp, ORDER_TIME_GTC, 0), "Sync mirror");
}

//+------------------------------------------------------------------+
//| Ladder                                                           |
//+------------------------------------------------------------------+
// Nearest grid level strictly beyond 'price' in the given direction
double NextGridLevel(double price, bool up)
{
   double off  = InpGridOffset * g_point;
   double base = MathFloor((price - off) / g_step) * g_step + off;
   double lvl  = up ? base + g_step : base;
   if(!up && lvl >= price) lvl -= g_step;
   return NormPrice(lvl);
}

void MaintainLadder(bool isBuy)
{
   MqlTick tick;
   if(!SymbolInfoTick(_Symbol, tick)) return;

   ENUM_ORDER_TYPE    otype = isBuy ? ORDER_TYPE_BUY_STOP : ORDER_TYPE_SELL_STOP;
   ENUM_POSITION_TYPE ptype = isBuy ? POSITION_TYPE_BUY   : POSITION_TYPE_SELL;

   // side full -> no pending orders on that side
   int openSide = CountPositions(ptype);
   int maxSide  = isBuy ? InpMaxBuys : InpMaxSells;
   if(openSide >= maxSide) { DeleteOrders(otype); return; }

   double minGap = MathMax((double)InpMinGapFromPrice * g_point, MinStopDistance() + g_point);
   double ref    = isBuy ? tick.ask + minGap : tick.bid - minGap;

   // desired levels
   int nLv = (InpSyncReverse && !InpLadderWhenFlat) ? 1 : InpLevelsEachSide;
   double levels[];
   ArrayResize(levels, nLv);
   double lvl = NextGridLevel(ref, isBuy);
   for(int k = 0; k < nLv; k++)
   {
      levels[k] = lvl;
      lvl = NormPrice(isBuy ? lvl + g_step : lvl - g_step);
   }

   double tol = g_tickSize * 0.5;

   // 1) delete orders that are no longer on a desired level
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong t = OrderGetTicket(i);
      if(t == 0 || !IsOurOrder(otype)) continue;
      double op = OrderGetDouble(ORDER_PRICE_OPEN);
      bool keep = false;
      for(int k = 0; k < nLv; k++)
         if(MathAbs(op - levels[k]) < tol) { keep = true; break; }
      if(!keep) CheckResult(trade.OrderDelete(t), "Delete off-grid");
   }

   // 2) place missing levels (respect remaining capacity on this side)
   int capacity = maxSide - openSide;
   for(int k = 0; k < nLv && capacity > 0; k++)
   {
      if(OrderExistsAt(otype, levels[k], tol)) continue;
      if(PositionOpenNear(ptype, levels[k], g_step * 0.5)) continue;  // already holding that level

      double sl = 0, tp = 0;
      CalcStops(isBuy, levels[k], sl, tp);
      double lots = CalcLots();
      if(lots <= 0) return;

      bool ok = isBuy
         ? trade.BuyStop (lots, levels[k], _Symbol, sl, tp, ORDER_TIME_GTC, 0, InpComment)
         : trade.SellStop(lots, levels[k], _Symbol, sl, tp, ORDER_TIME_GTC, 0, InpComment);
      CheckResult(ok, isBuy ? "BuyStop" : "SellStop");
   }
}

bool IsOurOrder(ENUM_ORDER_TYPE type)
{
   return OrderGetString(ORDER_SYMBOL) == _Symbol &&
          (ulong)OrderGetInteger(ORDER_MAGIC) == InpMagic &&
          (ENUM_ORDER_TYPE)OrderGetInteger(ORDER_TYPE) == type;
}

bool OrderExistsAt(ENUM_ORDER_TYPE type, double price, double tol)
{
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong t = OrderGetTicket(i);
      if(t == 0 || !IsOurOrder(type)) continue;
      if(MathAbs(OrderGetDouble(ORDER_PRICE_OPEN) - price) < tol) return true;
   }
   return false;
}

bool PositionOpenNear(ENUM_POSITION_TYPE type, double price, double tol)
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(PositionGetTicket(i) == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if((ulong)PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
      if(PositionGetInteger(POSITION_TYPE) != type) continue;
      if(MathAbs(PositionGetDouble(POSITION_PRICE_OPEN) - price) < tol) return true;
   }
   return false;
}

void CalcStops(bool isBuy, double entry, double &sl, double &tp)
{
   double minDist = MinStopDistance() + g_point;
   sl = 0; tp = 0;
   // A buy fills at Ask but is stopped by Bid (and vice versa), so the SL
   // must clear the spread or it is hit on the first tick.
   double spread = (double)SymbolInfoInteger(_Symbol, SYMBOL_SPREAD) * g_point;
   double floorD = spread + InpStopBuffer * g_point;
   double d = (InpStopLoss > 0) ? InpStopLoss * g_point : floorD;
   d = MathMax(d, MathMax(floorD, minDist));
   sl = NormPrice(isBuy ? entry - d : entry + d);
   if(InpTakeProfit > 0)
   {
      double d = MathMax(InpTakeProfit * g_point, minDist);
      tp = NormPrice(isBuy ? entry + d : entry - d);
   }
}

//+------------------------------------------------------------------+
//| Trailing stop (spike-proof)                                      |
//|  - peak = best price since entry, built from EVERY tick          |
//|  - SL target = peak - trail (one jump, not tick-by-tick steps)   |
//|  - async modify, de-duplicated                                   |
//|  - virtual stop: if price is already back through the target,   |
//|    close at market instead of sending an SL the broker rejects   |
//+------------------------------------------------------------------+
int GetTrailState(ulong ticket, bool isBuy, long openMsc, double startPx)
{
   for(int i = 0; i < ArraySize(g_ts); i++)
      if(g_ts[i].ticket == ticket) return i;
   int n = ArraySize(g_ts);
   ArrayResize(g_ts, n + 1);
   g_ts[n].ticket  = ticket;
   g_ts[n].isBuy   = isBuy;
   g_ts[n].peak    = startPx;
   g_ts[n].lastMsc = openMsc;
   g_ts[n].sentSL  = 0;
   g_ts[n].sentMs  = 0;
   g_ts[n].closing = false;
   return n;
}

void CleanupTrailStates()
{
   for(int i = ArraySize(g_ts) - 1; i >= 0; i--)
   {
      if(PositionSelectByTicket(g_ts[i].ticket)) continue;
      int last = ArraySize(g_ts) - 1;
      if(i != last) g_ts[i] = g_ts[last];
      ArrayResize(g_ts, last);
   }
}

void UpdatePeak(int i, const MqlTick &now)
{
   if(InpUseTickHistory)
   {
      MqlTick tks[];
      int n = CopyTicks(_Symbol, tks, COPY_TICKS_INFO, (ulong)(g_ts[i].lastMsc + 1), 5000);
      for(int k = 0; k < n; k++)
      {
         if(g_ts[i].isBuy) { if(tks[k].bid > 0) g_ts[i].peak = MathMax(g_ts[i].peak, tks[k].bid); }
         else              { if(tks[k].ask > 0) g_ts[i].peak = MathMin(g_ts[i].peak, tks[k].ask); }
      }
      if(n > 0) g_ts[i].lastMsc = tks[n - 1].time_msc;
   }
   if(g_ts[i].isBuy) g_ts[i].peak = MathMax(g_ts[i].peak, now.bid);
   else              g_ts[i].peak = MathMin(g_ts[i].peak, now.ask);
   g_ts[i].lastMsc = MathMax(g_ts[i].lastMsc, now.time_msc);
}

double TrailDistance()
{
   int td = (InpTrailDistance > 0) ? InpTrailDistance : InpStopBuffer;
   if(InpNormalSpread > 0)
   {
      long spr = SymbolInfoInteger(_Symbol, SYMBOL_SPREAD);
      if(spr > InpNormalSpread) td += (int)(spr - InpNormalSpread);   // widen during spread spikes
   }
   return MathMax(td * g_point, MinStopDistance() + g_point);
}

void ManageTrailing()
{
   MqlTick tick;
   if(!SymbolInfoTick(_Symbol, tick)) return;
   CleanupTrailStates();

   double minDist = MinStopDistance() + g_point;
   double trail   = TrailDistance();
   double step    = InpTrailStep * g_point;
   ulong  nowMs   = GetTickCount64();

   for(int p = PositionsTotal() - 1; p >= 0; p--)
   {
      ulong ticket = PositionGetTicket(p);
      if(ticket == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if((ulong)PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;

      bool   isBuy = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY);
      double open  = PositionGetDouble(POSITION_PRICE_OPEN);
      double curSL = PositionGetDouble(POSITION_SL);
      double curTP = PositionGetDouble(POSITION_TP);
      double lots  = PositionGetDouble(POSITION_VOLUME);
      long   oMsc  = PositionGetInteger(POSITION_TIME_MSC);

      int i = GetTrailState(ticket, isBuy, oMsc, isBuy ? tick.bid : tick.ask);
      UpdatePeak(i, tick);
      if(g_ts[i].closing && nowMs - g_ts[i].sentMs < (ulong)InpResendMs) continue;

      double peak = g_ts[i].peak;
      if(!InpTrailFromEntry)
      {
         double best = isBuy ? peak - open : open - peak;
         if(best < InpTrailStart * g_point) continue;
      }

      double target = NormPrice(isBuy ? peak - trail : peak + trail);
      double px     = isBuy ? tick.bid : tick.ask;   // price that triggers the SL
      bool   better = (curSL == 0) || (isBuy ? target > curSL + g_point : target < curSL - g_point);

      // price already back through the level we want -> SL would be rejected
      bool breached = isBuy ? (px <= target) : (px >= target);
      if(breached)
      {
         if(InpVirtualStop && better)
         {
            bool ok = tradeFast.PositionClose(ticket);
            g_ts[i].closing = true;
            g_ts[i].sentMs  = nowMs;
            if(!ok) PrintFormat("Virtual close failed: %u", tradeFast.ResultRetcode());
            else if(InpSyncReverse && InpReverseOnVirtual)
               VirtualReverse(!isBuy, lots);
         }
         continue;
      }

      // closest the broker allows
      double sl = isBuy ? MathMin(target, NormPrice(px - minDist))
                        : MathMax(target, NormPrice(px + minDist));

      if(curSL != 0 && (isBuy ? sl < curSL + step : sl > curSL - step)) continue;
      if(g_ts[i].sentSL != 0 && nowMs - g_ts[i].sentMs < (ulong)InpResendMs &&
         (isBuy ? sl < g_ts[i].sentSL + step : sl > g_ts[i].sentSL - step)) continue;

      bool ok = tradeFast.PositionModify(ticket, sl, curTP);
      g_ts[i].sentSL = sl;
      g_ts[i].sentMs = nowMs;
      if(!ok) PrintFormat("Trail modify not sent: %u (%s)", tradeFast.ResultRetcode(),
                          tradeFast.ResultRetcodeDescription());
   }
}

// Market reverse after a virtual close (the mirror stop order may sit at a stale SL)
void VirtualReverse(bool buy, double lots)
{
   if(!InSession() || !SpreadOK()) return;
   if(CountPositions(buy ? POSITION_TYPE_BUY : POSITION_TYPE_SELL) > 0) return;  // mirror already filled
   DeleteOrders(buy ? ORDER_TYPE_BUY_STOP : ORDER_TYPE_SELL_STOP);
   MqlTick t;
   if(!SymbolInfoTick(_Symbol, t)) return;
   double sl, tp;
   CalcStops(buy, buy ? t.ask : t.bid, sl, tp);
   bool ok = buy ? tradeFast.Buy (lots, _Symbol, 0, sl, tp, InpComment + "_vrev")
                 : tradeFast.Sell(lots, _Symbol, 0, sl, tp, InpComment + "_vrev");
   if(!ok) PrintFormat("Virtual reverse failed: %u", tradeFast.ResultRetcode());
}

//+------------------------------------------------------------------+
//| Equity guards                                                    |
//+------------------------------------------------------------------+
void CheckDayRollover(bool force)
{
   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);
   dt.hour = 0; dt.min = 0; dt.sec = 0;
   datetime today = StructToTime(dt);
   if(!force && today == g_dayStart) return;

   g_dayStart = today;
   string gvDay = g_gvPrefix + "day", gvEq = g_gvPrefix + "dayeq", gvLk = g_gvPrefix + "daylock";

   if(GlobalVariableCheck(gvDay) && (datetime)GlobalVariableGet(gvDay) == today && GlobalVariableCheck(gvEq))
   {
      g_dayStartEquity = GlobalVariableGet(gvEq);
      g_dayLocked      = GlobalVariableCheck(gvLk) && GlobalVariableGet(gvLk) > 0;
   }
   else
   {
      g_dayStartEquity = MathMax(AccountInfoDouble(ACCOUNT_BALANCE), AccountInfoDouble(ACCOUNT_EQUITY));
      g_dayLocked      = false;
      GlobalVariableSet(gvDay, (double)today);
      GlobalVariableSet(gvEq,  g_dayStartEquity);
      GlobalVariableSet(gvLk,  0);
   }
   g_tradesToday = CountEntriesToday();
}

void CheckEquityGuards()
{
   double eq = AccountInfoDouble(ACCOUNT_EQUITY);
   if(InpMaxDrawdownPct > 0 && g_initBalance > 0 && !g_hardLocked &&
      eq <= g_initBalance * (1.0 - InpMaxDrawdownPct / 100.0))
   {
      g_hardLocked = true;
      Print("MAX DRAWDOWN hit. EA locked. Equity=", eq);
   }
   if(g_dayLocked || g_dayStartEquity <= 0) return;
   double pct = (eq - g_dayStartEquity) / g_dayStartEquity * 100.0;
   if((InpDailyLossPct > 0 && pct <= -InpDailyLossPct) ||
      (InpDailyTargetPct > 0 && pct >= InpDailyTargetPct))
   {
      g_dayLocked = true;
      GlobalVariableSet(g_gvPrefix + "daylock", 1);
      Print("Daily lock triggered. Day P/L % = ", DoubleToString(pct, 2));
   }
}

int CountEntriesToday()
{
   int n = 0;
   if(!HistorySelect(g_dayStart, TimeCurrent() + 86400)) return 0;
   for(int i = HistoryDealsTotal() - 1; i >= 0; i--)
   {
      ulong d = HistoryDealGetTicket(i);
      if(d == 0) continue;
      if((ulong)HistoryDealGetInteger(d, DEAL_MAGIC) != InpMagic) continue;
      if(HistoryDealGetString(d, DEAL_SYMBOL) != _Symbol) continue;
      if(HistoryDealGetInteger(d, DEAL_ENTRY) == DEAL_ENTRY_IN) n++;
   }
   return n;
}

//+------------------------------------------------------------------+
//| Helpers                                                          |
//+------------------------------------------------------------------+
double CalcLots()
{
   double vmin  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double vmax  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double vstep = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   double lots  = InpLots;
   if(InpLots <= 0)
   {
      double tickVal = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE_LOSS);
      if(tickVal <= 0) tickVal = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
      int slPts = (InpStopLoss > 0) ? InpStopLoss
                  : (int)SymbolInfoInteger(_Symbol, SYMBOL_SPREAD) + InpStopBuffer;
      double lossPerLot = MathMax(slPts, 1) * g_point / g_tickSize * tickVal;
      if(lossPerLot <= 0) return 0;
      lots = AccountInfoDouble(ACCOUNT_EQUITY) * InpRiskPercent / 100.0 / lossPerLot;
   }
   if(vstep > 0) lots = MathFloor(lots / vstep) * vstep;
   lots = MathMax(vmin, MathMin(vmax, lots));
   return NormalizeDouble(lots, 2);
}

double NormPrice(double p)
{ return NormalizeDouble(MathRound(p / g_tickSize) * g_tickSize, g_digits); }

double MinStopDistance()
{
   long stops  = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
   long freeze = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL);
   return (double)MathMax(stops, freeze) * g_point;
}

// Quiet-market filter: the live history showed entries taken in quiet
// markets lose, while fast markets carry the profit.
bool MarketActive()
{
   if(InpMinActivityRange <= 0 || InpActivitySecs <= 0) return true;
   static ulong lastMs = 0;
   static bool  lastOk = true;
   ulong nowMs = GetTickCount64();
   if(lastMs != 0 && nowMs - lastMs < 250) return lastOk;   // cache: CopyTicks is not free
   lastMs = nowMs;
   lastOk = true;
   MqlTick tks[];
   ulong from = (ulong)(TimeCurrent() - InpActivitySecs) * 1000;
   int n = CopyTicks(_Symbol, tks, COPY_TICKS_INFO, from, 100000);
   if(n <= 0) return true;   // no data: don't block
   double hi = 0, lo = DBL_MAX;
   for(int k = 0; k < n; k++)
   {
      if(tks[k].bid <= 0) continue;
      hi = MathMax(hi, tks[k].bid);
      lo = MathMin(lo, tks[k].bid);
   }
   if(hi <= 0) return true;
   lastOk = (hi - lo) >= InpMinActivityRange * g_point;
   return lastOk;
}

bool SpreadOK()
{
   if(InpMaxSpread <= 0) return true;
   return SymbolInfoInteger(_Symbol, SYMBOL_SPREAD) <= InpMaxSpread;
}

bool InSession()
{
   if(!InpUseSession) return true;
   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);
   if(dt.day_of_week == 0 || dt.day_of_week == 6) return false;
   int now = dt.hour * 60 + dt.min;
   if(g_sessStartMin <= g_sessEndMin) return now >= g_sessStartMin && now < g_sessEndMin;
   return now >= g_sessStartMin || now < g_sessEndMin;
}

bool ParseHHMM(string s, int &minutes)
{
   string parts[];
   if(StringSplit(s, ':', parts) != 2) return false;
   int h = (int)StringToInteger(parts[0]), m = (int)StringToInteger(parts[1]);
   if(h < 0 || h > 23 || m < 0 || m > 59) return false;
   minutes = h * 60 + m;
   return true;
}

int CountPositions(int type)   // -1 = both sides
{
   int n = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(PositionGetTicket(i) == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if((ulong)PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
      if(type >= 0 && PositionGetInteger(POSITION_TYPE) != type) continue;
      n++;
   }
   return n;
}

int CountOrders(int type)      // -1 = all
{
   int n = 0;
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      if(OrderGetTicket(i) == 0) continue;
      if(OrderGetString(ORDER_SYMBOL) != _Symbol) continue;
      if((ulong)OrderGetInteger(ORDER_MAGIC) != InpMagic) continue;
      if(type >= 0 && OrderGetInteger(ORDER_TYPE) != type) continue;
      n++;
   }
   return n;
}

void DeleteOrders(int type)    // -1 = all
{
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong t = OrderGetTicket(i);
      if(t == 0) continue;
      if(OrderGetString(ORDER_SYMBOL) != _Symbol) continue;
      if((ulong)OrderGetInteger(ORDER_MAGIC) != InpMagic) continue;
      if(type >= 0 && OrderGetInteger(ORDER_TYPE) != type) continue;
      CheckResult(trade.OrderDelete(t), "OrderDelete");
   }
}

void ClosePositions(int type)  // -1 = all
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong t = PositionGetTicket(i);
      if(t == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if((ulong)PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
      if(type >= 0 && PositionGetInteger(POSITION_TYPE) != type) continue;
      CheckResult(trade.PositionClose(t), "PositionClose");
   }
}

void CheckResult(bool sent, string what)
{
   uint rc = trade.ResultRetcode();
   if(sent && (rc == TRADE_RETCODE_DONE || rc == TRADE_RETCODE_PLACED || rc == TRADE_RETCODE_DONE_PARTIAL))
      return;
   PrintFormat("%s failed: retcode=%u (%s)", what, rc, trade.ResultRetcodeDescription());
}

void UpdatePanel()
{
   if(MQLInfoInteger(MQL_TESTER) && !MQLInfoInteger(MQL_VISUAL_MODE)) return;
   double eq  = AccountInfoDouble(ACCOUNT_EQUITY);
   double pct = g_dayStartEquity > 0 ? (eq - g_dayStartEquity) / g_dayStartEquity * 100.0 : 0;
   string status = g_hardLocked ? "LOCKED (max DD)" : g_dayLocked ? "LOCKED (daily)" :
                   !InSession() ? "Outside session" : !SpreadOK() ? "Spread too wide" :
                   !MarketActive() ? "Quiet market" : "Active";
   Comment(StringFormat(
      "HFT Grid Stop EA v3.3\nStatus: %s\nSpread: %d pts | Grid: %d pts x %d\n"
      "Buys: %d (stops %d) | Sells: %d (stops %d)\nDay P/L: %.2f%% | Trades today: %d",
      status, (int)SymbolInfoInteger(_Symbol, SYMBOL_SPREAD), InpGridStep, InpLevelsEachSide,
      CountPositions(POSITION_TYPE_BUY), CountOrders(ORDER_TYPE_BUY_STOP),
      CountPositions(POSITION_TYPE_SELL), CountOrders(ORDER_TYPE_SELL_STOP),
      pct, g_tradesToday));
}
//+------------------------------------------------------------------+

//+------------------------------------------------------------------+
//| Settings record: print every input to the Experts log and save a |
//| dated .set file (MQL5\Files\HFT_settings\) on every start.       |
//+------------------------------------------------------------------+
void SettingsAdd(string &s[], const string name, const string value)
{
   int n = ArraySize(s); ArrayResize(s, n + 1); s[n] = name + "=" + value;
}

void RecordSettings()
{
   string s[];
   SettingsAdd(s, "InpGridStep", (string)InpGridStep);
   SettingsAdd(s, "InpGridOffset", (string)InpGridOffset);
   SettingsAdd(s, "InpLevelsEachSide", (string)InpLevelsEachSide);
   SettingsAdd(s, "InpMinGapFromPrice", (string)InpMinGapFromPrice);
   SettingsAdd(s, "InpSyncReverse", (InpSyncReverse?"true":"false"));
   SettingsAdd(s, "InpLadderWhenFlat", (InpLadderWhenFlat?"true":"false"));
   SettingsAdd(s, "InpLots", DoubleToString(InpLots,2));
   SettingsAdd(s, "InpRiskPercent", DoubleToString(InpRiskPercent,2));
   SettingsAdd(s, "InpStopLoss", (string)InpStopLoss);
   SettingsAdd(s, "InpStopBuffer", (string)InpStopBuffer);
   SettingsAdd(s, "InpTakeProfit", (string)InpTakeProfit);
   SettingsAdd(s, "InpMaxBuys", (string)InpMaxBuys);
   SettingsAdd(s, "InpMaxSells", (string)InpMaxSells);
   SettingsAdd(s, "InpStopAndReverse", (InpStopAndReverse?"true":"false"));
   SettingsAdd(s, "InpTrailFromEntry", (InpTrailFromEntry?"true":"false"));
   SettingsAdd(s, "InpTrailStart", (string)InpTrailStart);
   SettingsAdd(s, "InpTrailDistance", (string)InpTrailDistance);
   SettingsAdd(s, "InpTrailStep", (string)InpTrailStep);
   SettingsAdd(s, "InpAsyncTrail", (InpAsyncTrail?"true":"false"));
   SettingsAdd(s, "InpUseTickHistory", (InpUseTickHistory?"true":"false"));
   SettingsAdd(s, "InpVirtualStop", (InpVirtualStop?"true":"false"));
   SettingsAdd(s, "InpReverseOnVirtual", (InpReverseOnVirtual?"true":"false"));
   SettingsAdd(s, "InpNormalSpread", (string)InpNormalSpread);
   SettingsAdd(s, "InpTimerMs", (string)InpTimerMs);
   SettingsAdd(s, "InpResendMs", (string)InpResendMs);
   SettingsAdd(s, "InpMaxSpread", (string)InpMaxSpread);
   SettingsAdd(s, "InpUseSession", (InpUseSession?"true":"false"));
   SettingsAdd(s, "InpSessionStart", InpSessionStart);
   SettingsAdd(s, "InpSessionEnd", InpSessionEnd);
   SettingsAdd(s, "InpCloseOutside", (InpCloseOutside?"true":"false"));
   SettingsAdd(s, "InpMaxTradesPerDay", (string)InpMaxTradesPerDay);
   SettingsAdd(s, "InpGridUpdateMs", (string)InpGridUpdateMs);
   SettingsAdd(s, "InpMinActivityRange", (string)InpMinActivityRange);
   SettingsAdd(s, "InpActivitySecs", (string)InpActivitySecs);
   SettingsAdd(s, "InpDailyTargetPct", DoubleToString(InpDailyTargetPct,2));
   SettingsAdd(s, "InpDailyLossPct", DoubleToString(InpDailyLossPct,2));
   SettingsAdd(s, "InpMaxDrawdownPct", DoubleToString(InpMaxDrawdownPct,2));
   SettingsAdd(s, "InpCloseOnLock", (InpCloseOnLock?"true":"false"));
   SettingsAdd(s, "InpMagic", (string)InpMagic);
   SettingsAdd(s, "InpSlippage", (string)InpSlippage);
   SettingsAdd(s, "InpComment", InpComment);
   SettingsAdd(s, "InpDeleteOnDeinit", (InpDeleteOnDeinit?"true":"false"));

   string stamp = TimeToString(TimeCurrent(), TIME_DATE|TIME_MINUTES);
   PrintFormat("SETTINGS %s %s acct=%I64d server=%s time=%s (%d inputs)", MQLInfoString(MQL_PROGRAM_NAME),
               _Symbol, AccountInfoInteger(ACCOUNT_LOGIN), AccountInfoString(ACCOUNT_SERVER), stamp, ArraySize(s));
   string line = "";
   for(int i = 0; i < ArraySize(s); i++)
   {
      line += (line == "" ? "" : "  ") + s[i];
      if(StringLen(line) > 180 || i == ArraySize(s) - 1) { Print("SETTINGS ", line); line = ""; }
   }

   if(MQLInfoInteger(MQL_TESTER) || MQLInfoInteger(MQL_OPTIMIZATION)) return;
   StringReplace(stamp, ".", ""); StringReplace(stamp, ":", ""); StringReplace(stamp, " ", "_");
   string sym = _Symbol; StringReplace(sym, " ", "_"); StringReplace(sym, "(", ""); StringReplace(sym, ")", "");
   string file = "HFT_settings\\" + sym + "_" + (string)InpMagic + "_" + stamp + ".set";
   int h = FileOpen(file, FILE_WRITE|FILE_TXT|FILE_UNICODE);
   if(h == INVALID_HANDLE) { PrintFormat("SETTINGS could not write %s (err %d)", file, GetLastError()); return; }
   FileWriteString(h, "; " + MQLInfoString(MQL_PROGRAM_NAME) + " " + _Symbol + " acct " + (string)AccountInfoInteger(ACCOUNT_LOGIN)
                      + " " + AccountInfoString(ACCOUNT_SERVER) + " started " + TimeToString(TimeCurrent(), TIME_DATE|TIME_SECONDS) + "\r\n");
   for(int i = 0; i < ArraySize(s); i++) FileWriteString(h, s[i] + "\r\n");
   FileClose(h);
   Print("SETTINGS saved to MQL5\\Files\\", file);
}
