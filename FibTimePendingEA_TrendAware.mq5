//+------------------------------------------------------------------+
//|                 FibTimePendingEA_TrendAware.mq5                  |
//|   Auto Pending Orders by Fibonacci Time + Real-Time Trend Filter |
//|   Safer & Adaptive Edition (ATR + Risk & News Guards)            |
//|   Author: Fajri & ChatGPT (GPT-5 Thinking)                       |
//|   Year: 2025                                                     |
//+------------------------------------------------------------------+
#property copyright "Copyright 2025"
#property link      "https://www.mql5.com"
#property version   "2.00"
#property strict

#include <Trade/Trade.mqh>
CTrade trade;

//================= USER SETTINGS =================//
// --- Money & risk
input double   SafetyFactor              = 0.50;     // % free margin untuk estimasi lot max
input double   Lots                      = 0.10;     // lot target (dibatasi max & step)
input double   DailyMaxDrawdownPct       = 3.0;      // batas rugi harian (% dari saldo awal hari) → stop trading
input double   DailyMaxDrawdownMoney     = 0.0;      // batas rugi harian (uang). 0=nonaktif

// --- Broker constraints
input int      SlippagePoints            = 10;       // deviation (points)
input double   MaxSpreadPoints           = 500.0;    // batas spread (points)
input int      MinEntryDistancePoints    = 10;       // jarak minimal entry dari market (points)
input int      PendingExpireHours        = 24;       // masa berlaku pending (jam)
input long     Magic                     = 20251031; // magic number
input bool     DrawLevels                = true;     // tampilkan garis/label

// --- Fibonacci session schedule (UTC anchors)
input bool UseGroup1 = true; // 01:15 — 13:15
input bool UseGroup2 = true; // 08:15 — 05:15
input bool UseGroup3 = true; // 13:15 — 03:15
input bool UseGroup4 = true; // 18:15 — 13:15

// --- Trend filter
input bool            UseTrendFilter     = true;
input ENUM_TIMEFRAMES TrendTF            = PERIOD_H1;
input int             TrendEMAPeriod     = 200;
input int             SlopeLookback      = 5;
input double          MinSlopePoints     = 1.0;
input bool            UseRSIConfirm      = false;
input int             TrendRSIPeriod     = 14;
input double          RSI_Bull           = 52.0;
input double          RSI_Bear           = 48.0;
input bool            PlaceOnSideways    = false;

// --- Volatility filter (ATR on M15)
input bool    UseATRFilter               = true;
input int     ATRPeriod                  = 14;
input double  MaxATRPoints               = 1200;     // skip jika ATR > ini (vol terlalu liar)
input double  MinATRPoints               = 80;       // skip jika ATR < ini (market terlalu sepi)

// --- ATR Stops/Targets (optional)
input bool    UseATRStops                = true;
input double  ATR_SL_Mult                = 2.2;      // SL = ATR * mult
input double  ATR_TP_Mult                = 2.8;      // TP = ATR * mult

// --- Order policy (anti-spam)
input int     MaxOrdersPerGroupPerSide   = 1;        // 1 = hanya 1 order per side (BUY/SELL) per sesi
input bool    AvoidIfGroupActive         = true;     // jangan pasang baru jika masih ada pending/posisi grup ini

// --- News filter (MT5 Economic Calendar)
input bool    UseNewsFilter              = false;    // perlu Calendar aktif di terminal
input int     NewsBlockMinutesBefore     = 30;       // blok sebelum rilis news
input int     NewsBlockMinutesAfter      = 30;       // blok setelah rilis news
input int     NewsMinImportance          = 2;        // 0=low,1=medium,2=high (ambil event >= level ini)

// --- Visual colors
input color ColBuy    = clrDeepSkyBlue;
input color ColSell   = clrTomato;
input color ColMid    = clrSilver;
input color ColZero   = clrOrange;

//================= GLOBALS =================//
struct GroupSpec { int hh0; int mm0; int hh1; int mm1; string tag; bool enabled; };
GroupSpec groups[4];

datetime lastPlacedG1 = 0, lastPlacedG2 = 0, lastPlacedG3 = 0, lastPlacedG4 = 0;
datetime lastM15Bar   = 0;

int hEMA = INVALID_HANDLE;
int hRSI = INVALID_HANDLE;
int hATR = INVALID_HANDLE;

double dayStartBalance = 0.0;
double dayStartEquity  = 0.0;
int     dayOfYearRef   = -1;

//================= PROTOTYPES =================//
void     TryPlaceForGroup(GroupSpec &g, datetime &lastPlacedRef);
void     PlaceSchemeOrders(double zeroP, double oneP, string grpTag, int bias);
int      MarketBias(double zeroP, double oneP);
int      LotDigitsFromStep();
double   RoundLot(double vol);
double   LevelPrice(double zeroP, double oneP, double level);
bool     PlacePending(bool isBuy, double entry, double sl, double tp, const string name, const string grpTag);
void     CancelOldPendings(const string grpTag);
bool     GetEMABuf(double &ema0, double &emaN);
bool     GetRSI(double &rsi0);
bool     GetATR(double &atrPts);
int      GMTOffsetSeconds();
datetime MakeTodayUTC(int hh, int mm);
datetime PriorSameTimeUTC(int hh, int mm, datetime refUTC);
bool     GetOpenAtUTC(datetime utcWhen, double &priceOut);
void     HLine(const string name, const double price, const color clr);
void     TLabel(const string name, const string txt, const double price, const color clr);
void     ShowBiasText(const string grpTag, const string txt, const color c);
double   ComputeMaxLot(double entryPrice);
bool     GroupHasActiveOrders(const string grpTag);
bool     CheckDailyLossLimit();
bool     IsNewsBlocked(datetime nowServer);
void     CalcStops(bool isBuy, double entry, double atrPts, bool atrOK, double Lm0382, double L0382, double L052, double Lm052, double &outSL, double &outTP);

//================= INIT =================//
int OnInit()
{
   // Group 1
   groups[0].hh0=1;  groups[0].mm0=15; groups[0].hh1=13; groups[0].mm1=15; groups[0].tag="G1"; groups[0].enabled=UseGroup1;
   // Group 2
   groups[1].hh0=8;  groups[1].mm0=15; groups[1].hh1=5;  groups[1].mm1=15; groups[1].tag="G2"; groups[1].enabled=UseGroup2;
   // Group 3
   groups[2].hh0=13; groups[2].mm0=15; groups[2].hh1=3;  groups[2].mm1=15; groups[2].tag="G3"; groups[2].enabled=UseGroup3;
   // Group 4
   groups[3].hh0=18; groups[3].mm0=15; groups[3].hh1=13; groups[3].mm1=15; groups[3].tag="G4"; groups[3].enabled=UseGroup4;

   if(UseTrendFilter)
   {
      hEMA = iMA(_Symbol, TrendTF, TrendEMAPeriod, 0, MODE_EMA, PRICE_CLOSE);
      if(UseRSIConfirm) hRSI = iRSI(_Symbol, TrendTF, TrendRSIPeriod, PRICE_CLOSE);
      if(hEMA == INVALID_HANDLE) Print("⚠ EMA handle invalid");
      if(UseRSIConfirm && hRSI == INVALID_HANDLE) Print("⚠ RSI handle invalid");
   }
   if(UseATRFilter || UseATRStops)
   {
      hATR = iATR(_Symbol, PERIOD_M15, ATRPeriod);
      if(hATR == INVALID_HANDLE) Print("⚠ ATR handle invalid");
   }

   // daily baseline
   MqlDateTime st; TimeToStruct(TimeCurrent(), st);
   dayOfYearRef   = st.day_of_year;
   dayStartBalance= AccountInfoDouble(ACCOUNT_BALANCE);
   dayStartEquity = AccountInfoDouble(ACCOUNT_EQUITY);

   lastM15Bar = 0;
   PrintFormat("✅ EA Initialized (offset=%d sec) | Daily baseline=%.2f", GMTOffsetSeconds(), dayStartBalance);
   return(INIT_SUCCEEDED);
}

//================= DEINIT =================//
void OnDeinit(const int reason)
{
   if(hEMA != INVALID_HANDLE) { IndicatorRelease(hEMA); hEMA = INVALID_HANDLE; }
   if(hRSI != INVALID_HANDLE) { IndicatorRelease(hRSI); hRSI = INVALID_HANDLE; }
   if(hATR != INVALID_HANDLE) { IndicatorRelease(hATR); hATR = INVALID_HANDLE; }
   Print("❎ EA Stopped / Removed.");
}

//================= TICK =================//
void OnTick()
{
   // Rollover baseline harian
   MqlDateTime st; TimeToStruct(TimeCurrent(), st);
   if(st.day_of_year != dayOfYearRef)
   {
      dayOfYearRef    = st.day_of_year;
      dayStartBalance = AccountInfoDouble(ACCOUNT_BALANCE);
      dayStartEquity  = AccountInfoDouble(ACCOUNT_EQUITY);
      PrintFormat("📅 New day baseline: Balance=%.2f Equity=%.2f", dayStartBalance, dayStartEquity);
   }

   if(CheckDailyLossLimit())
      return; // stop trading hari ini

   // Eksekusi hanya saat bar M15 baru
   datetime curBar = iTime(_Symbol, PERIOD_M15, 0);
   if(curBar == lastM15Bar) return;
   lastM15Bar = curBar;

   // News filter (opsional)
   if(UseNewsFilter && IsNewsBlocked(TimeCurrent()))
   {
      Print("📰 News window active → skip this bar");
      return;
   }

   // Volatility filter global (opsional)
   if(UseATRFilter)
   {
      double atrPts;
      if(GetATR(atrPts))
      {
         if(atrPts > MaxATRPoints || atrPts < MinATRPoints)
         {
            PrintFormat("⛔ ATR filter: ATR=%.1f pts (limits: %.1f .. %.1f) → skip", atrPts, MinATRPoints, MaxATRPoints);
            return;
         }
      }
   }

   TryPlaceForGroup(groups[0], lastPlacedG1);
   TryPlaceForGroup(groups[1], lastPlacedG2);
   TryPlaceForGroup(groups[2], lastPlacedG3);
   TryPlaceForGroup(groups[3], lastPlacedG4);
}

//================= UTIL: WAKTU =================//
int GMTOffsetSeconds(){ return (int)(TimeCurrent() - TimeGMT()); }

datetime MakeTodayUTC(int hh, int mm)
{
   MqlDateTime g; TimeToStruct(TimeGMT(), g);
   g.hour=hh; g.min=mm; g.sec=0;
   return StructToTime(g);
}

datetime PriorSameTimeUTC(int hh, int mm, datetime refUTC)
{
   MqlDateTime g; TimeToStruct(refUTC, g);
   g.hour=hh; g.min=mm; g.sec=0;
   datetime t = StructToTime(g);
   if(t >= refUTC) t -= 86400;
   return t;
}

bool GetOpenAtUTC(datetime utcWhen, double &priceOut)
{
   datetime serverWhen = utcWhen + GMTOffsetSeconds();
   int shift = iBarShift(_Symbol, PERIOD_M15, serverWhen, true);
   if(shift < 0) return false;
   priceOut = iOpen(_Symbol, PERIOD_M15, shift);
   return (priceOut > 0.0);
}

//================= VISUAL =================//
void HLine(const string name, const double price, const color clr)
{
   if(!DrawLevels) return;
   if(ObjectFind(0, name) == -1)
   {
      ObjectCreate(0, name, OBJ_HLINE, 0, 0, 0);
      ObjectSetInteger(0, name, OBJPROP_COLOR, clr);
      ObjectSetInteger(0, name, OBJPROP_STYLE, STYLE_DOT);
      ObjectSetInteger(0, name, OBJPROP_WIDTH, 1);
   }
   ObjectSetDouble(0, name, OBJPROP_PRICE, price);
}

void TLabel(const string name, const string txt, const double price, const color clr)
{
   if(!DrawLevels) return;
   datetime now = TimeCurrent();
   if(ObjectFind(0, name) == -1)
   {
      ObjectCreate(0, name, OBJ_TEXT, 0, now, price);
      ObjectSetInteger(0, name, OBJPROP_COLOR, clr);
      ObjectSetInteger(0, name, OBJPROP_FONTSIZE, 9);
   }
   ObjectMove(0, name, 0, now, price);
   ObjectSetString(0, name, OBJPROP_TEXT, txt);
}

void ShowBiasText(const string grpTag, const string txt, const color c)
{
   double chartPrice = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   TLabel(grpTag + "_BIAS", "Bias: " + txt, chartPrice, c);
}

//================= CALCS =================//
double LevelPrice(double zeroP, double oneP, double level)
{
   return zeroP + level * (oneP - zeroP);
}

int LotDigitsFromStep()
{
   double step = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(step <= 0) step = 0.01;
   int d=0; double s=step;
   while(s < 1.0 && d < 8){ s*=10.0; d++; }
   return d;
}

double RoundLot(double vol)
{
   double step = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   double vmin = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double vmax = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   if(step <= 0) step=0.01;
   if(vmin <= 0) vmin=step;
   if(vmax <= 0) vmax=1000.0;

   if(vol < vmin) vol = vmin;
   if(vol > vmax) vol = vmax;

   long steps = (long)MathFloor(vol/step + 1e-8);
   double out = steps * step;
   return NormalizeDouble(out, LotDigitsFromStep());
}

//================= TREND / ATR =================//
bool GetEMABuf(double &ema0, double &emaN)
{
   ema0=0; emaN=0;
   if(hEMA==INVALID_HANDLE) return false;
   int need = MathMax(2, SlopeLookback+1);
   double buf[];
   int copied = CopyBuffer(hEMA, 0, 0, need, buf);
   if(copied <= 0 || ArraySize(buf) <= SlopeLookback) return false;
   ema0 = buf[0];
   emaN = buf[SlopeLookback];
   return true;
}

bool GetRSI(double &rsi0)
{
   if(!UseRSIConfirm){ rsi0=50; return true; }
   if(hRSI==INVALID_HANDLE) return false;
   double b[];
   if(CopyBuffer(hRSI, 0, 0, 1, b) <= 0) return false;
   rsi0 = b[0];
   return true;
}

bool GetATR(double &atrPts)
{
   atrPts = 0.0;
   if(hATR==INVALID_HANDLE) return false;
   double a[];
   if(CopyBuffer(hATR, 0, 0, 1, a) <= 0) return false;
   atrPts = a[0] / _Point;
   return (atrPts > 0);
}

int MarketBias(double zeroP, double oneP)
{
   if(!UseTrendFilter) return 0;

   int anchorSign  = (oneP > zeroP) ? 1 : ((oneP < zeroP) ? -1 : 0);
   double anchorSc = 0.6 * anchorSign;

   double ema0, emaN; double emaSc=0.0;
   bool emaOK = GetEMABuf(ema0, emaN);
   if(emaOK)
   {
      double slopePts = (ema0 - emaN) / _Point;
      if(slopePts > 0)      emaSc = MathMin(1.0,  slopePts/MinSlopePoints) * 0.25;
      else if(slopePts < 0) emaSc = -MathMin(1.0, MathAbs(slopePts)/MinSlopePoints) * 0.25;
   }

   double rsiVal, rsiSc=0.0;
   GetRSI(rsiVal);
   if(UseRSIConfirm)
   {
      if(rsiVal >= RSI_Bull)      rsiSc = 0.15;
      else if(rsiVal <= RSI_Bear) rsiSc = -0.15;
   }

   double total = anchorSc + emaSc + rsiSc;
   if(total >  0.25) return  1;
   if(total < -0.25) return -1;
   return 0;
}

//================= RISK & ORDERS =================//
double ComputeMaxLot(double entryPrice)
{
   double freeMargin   = AccountInfoDouble(ACCOUNT_MARGIN_FREE);
   long   leverage     = AccountInfoInteger(ACCOUNT_LEVERAGE);
   double contractSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_CONTRACT_SIZE);
   double step         = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   double minLot       = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLotSym    = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);

   if(step<=0.0) step=0.01;
   if(minLot<=0.0) minLot=step;
   if(maxLotSym<=0.0) maxLotSym=1000.0;

   double marginPerLot;
   if(!OrderCalcMargin(ORDER_TYPE_BUY,_Symbol,1.0,entryPrice,marginPerLot) || marginPerLot<=0)
   {
      if(contractSize<=0 || leverage<=0) return 0.0;
      marginPerLot=(contractSize * entryPrice)/leverage;
   }
   if(marginPerLot<=0) return 0.0;

   double rawLots = (freeMargin * SafetyFactor) / marginPerLot;
   if(rawLots<=0) return 0.0;

   long steps = (long)MathFloor(rawLots/step);
   double lot = steps * step;
   if(lot > maxLotSym) lot = maxLotSym;
   if(lot < minLot) return 0.0;

   return NormalizeDouble(lot, LotDigitsFromStep());
}

ENUM_ORDER_TYPE PendingTypeForBuy(double entry)
{
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   return (entry >= ask ? ORDER_TYPE_BUY_STOP : ORDER_TYPE_BUY_LIMIT);
}
ENUM_ORDER_TYPE PendingTypeForSell(double entry)
{
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   return (entry <= bid ? ORDER_TYPE_SELL_STOP : ORDER_TYPE_SELL_LIMIT);
}

bool PlacePending(bool isBuy, double entry, double sl, double tp, const string name, const string grpTag)
{
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   if(ask<=0 || bid<=0){ Print("⚠ invalid market price"); return false; }

   // Spread guard
   double spreadPts = (ask - bid) / _Point;
   if(spreadPts > MaxSpreadPoints){ Print("⚠ Spread too big → skip"); return false; }

   // Broker stops & distance from market
   int brokerStopPts = (int)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
   int requirePts    = (int)MathMax((double)MinEntryDistancePoints, (double)brokerStopPts + 1.0);
   double curPrice   = isBuy ? ask : bid;
   double distPts    = MathAbs(entry - curPrice)/_Point;
   if(distPts < requirePts)
   {
      PrintFormat("⚠ Entry too close (%.1f < %d pts) → skip %s", distPts, requirePts, name);
      return false;
   }

   // Lot
   double maxLot  = ComputeMaxLot(entry);
   if(maxLot<=0){ Print("⚠ No margin"); return false; }
   double finalLot= RoundLot(MathMin(Lots, maxLot));

   // Normalize prices
   double nEntry = NormalizeDouble(entry, _Digits);
   double nSL    = (sl>0 ? NormalizeDouble(sl, _Digits) : 0.0);
   double nTP    = (tp>0 ? NormalizeDouble(tp, _Digits) : 0.0);

   // Ensure SL/TP gap >= requirePts (else set 0)
   if(nSL>0 && (MathAbs(nEntry-nSL)/_Point) < requirePts) nSL=0.0;
   if(nTP>0 && (MathAbs(nTP-nEntry)/_Point) < requirePts) nTP=0.0;

   MqlTradeRequest req; MqlTradeResult res;
   ZeroMemory(req); ZeroMemory(res);
   req.action     = TRADE_ACTION_PENDING;
   req.symbol     = _Symbol;
   req.magic      = Magic;
   req.volume     = finalLot;
   req.deviation  = SlippagePoints;
   req.comment    = grpTag + " " + name;
   req.price      = nEntry;
   req.type       = isBuy ? PendingTypeForBuy(nEntry) : PendingTypeForSell(nEntry);
   req.sl         = nSL;
   req.tp         = nTP;
   req.expiration = TimeCurrent() + PendingExpireHours*3600;

   if(!OrderSend(req, res))
   {
      PrintFormat("❌ OrderSend failed (%s) err=%d ret=%d", name, GetLastError(), res.retcode);
      return false;
   }
   PrintFormat("✅ Pending %s placed @ %.*f lot=%.*f", name, _Digits, nEntry, LotDigitsFromStep(), finalLot);
   return true;
}

//================= HOUSEKEEPING =================//
void CancelOldPendings(const string grpTag)
{
   int total = OrdersTotal();
   for(int i=total-1;i>=0;--i)
   {
      ulong ticket = OrderGetTicket(i);
      if(ticket==0) continue;
      if(!OrderSelect(ticket)) continue;

      long  mg = (long)OrderGetInteger(ORDER_MAGIC);
      int   st = (int)OrderGetInteger(ORDER_STATE);
      string c = OrderGetString(ORDER_COMMENT);

      if(mg==Magic && StringFind(c, grpTag) != -1 && (st==ORDER_STATE_PLACED || st==ORDER_STATE_PARTIAL))
      {
         if(!trade.OrderDelete(ticket))
            PrintFormat("⚠ Delete failed ticket=%I64u (%s)", ticket, grpTag);
         else
            PrintFormat("🧹 Deleted old pending ticket=%I64u (%s)", ticket, grpTag);
      }
   }
}

bool GroupHasActiveOrders(const string grpTag)
{
   // true jika masih ada pending/position dgn komentar berisi tag grup
   int total = OrdersTotal();
   for(int i=0;i<total;i++)
   {
      ulong ticket = OrderGetTicket(i);
      if(ticket==0) continue;
      if(!OrderSelect(ticket)) continue;
      long mg=(long)OrderGetInteger(ORDER_MAGIC);
      string c=OrderGetString(ORDER_COMMENT);
      int st=(int)OrderGetInteger(ORDER_STATE);
      if(mg==Magic && StringFind(c, grpTag)!=-1 && (st==ORDER_STATE_PLACED || st==ORDER_STATE_PARTIAL))
         return true;
   }
   // Positions
   int poss = PositionsTotal();
   for(int j=0;j<poss;j++)
   {
      if(!PositionSelectByTicket(PositionGetTicket(j))) continue;
      long mg=(long)PositionGetInteger(POSITION_MAGIC);
      string c=PositionGetString(POSITION_COMMENT);
      if(mg==Magic && StringFind(c, grpTag)!=-1) return true;
   }
   return false;
}

bool CheckDailyLossLimit()
{
   double eq = AccountInfoDouble(ACCOUNT_EQUITY);
   double balDropPct = (dayStartBalance>0.0) ? (100.0*(dayStartBalance - eq)/dayStartBalance) : 0.0;
   double dropMoney  = dayStartBalance - eq;

   bool hitPct   = (DailyMaxDrawdownPct>0.0 && balDropPct >= DailyMaxDrawdownPct);
   bool hitMoney = (DailyMaxDrawdownMoney>0.0 && dropMoney >= DailyMaxDrawdownMoney);

   if(hitPct || hitMoney)
   {
      PrintFormat("🛑 Daily loss limit hit: drop=%.2f (%.2f%%). Trading paused for today.", dropMoney, balDropPct);
      return true;
   }
   return false;
}

//================= NEWS FILTER (optional) =================//
bool IsNewsBlocked(datetime nowServer)
{
   if(!UseNewsFilter) return false;

   datetime fromTime = nowServer - (NewsBlockMinutesBefore)*60;
   datetime toTime   = nowServer + (NewsBlockMinutesAfter)*60;

   MqlCalendarValue values[];
   int count = CalendarValueHistory(values, fromTime, toTime);

   if(count <= 0) return false;

   for(int i=0; i<count; i++)
   {
      MqlCalendarEvent event;
      if(CalendarEventById(values[i].event_id, event))
      {
         if((int)event.importance >= NewsMinImportance)
         {
            datetime eventTime = values[i].time;
            if(eventTime >= fromTime && eventTime <= toTime)
            {
               PrintFormat("📰 Blocking due to news: %s (imp=%d) at %s",
                          event.name, (int)event.importance, TimeToString(eventTime, TIME_DATE|TIME_MINUTES));
               return true;
            }
         }
      }
   }

   return false;
}

//================= HELPER: CALC STOPS =================//
void CalcStops(bool isBuy, double entry, double atrPts, bool atrOK,
               double Lm0382, double L0382, double L052, double Lm052,
               double &outSL, double &outTP)
{
   if(atrOK)
   {
      double slPts = ATR_SL_Mult * atrPts * _Point;
      double tpPts = ATR_TP_Mult * atrPts * _Point;
      outSL = isBuy ? entry - slPts : entry + slPts;
      outTP = isBuy ? entry + tpPts : entry - tpPts;
   }
   else
   {
      // fallback ke target fibo default
      if(isBuy)
      {
         outSL = Lm0382;
         outTP = L052;
      }
      else
      {
         outSL = L0382;
         outTP = Lm052;
      }
   }
}

//================= SCHEME (ENTRY ENGINE) =================//
void PlaceSchemeOrders(double zeroP, double oneP, string grpTag, int bias)
{
   if(bias==0 && !PlaceOnSideways){ ShowBiasText(grpTag, "SIDE (skip)", clrYellow); return; }

   // Hindari dobel dalam grup
   if(AvoidIfGroupActive && GroupHasActiveOrders(grpTag))
   {
      PrintFormat("⏸ %s active → skip new orders", grpTag);
      return;
   }

   // Level utama
   double L1      = LevelPrice(zeroP, oneP,  1.0);
   double L052    = LevelPrice(zeroP, oneP,  0.52);
   double L0382   = LevelPrice(zeroP, oneP,  0.382);
   double L023    = LevelPrice(zeroP, oneP,  0.23);
   double L0      = LevelPrice(zeroP, oneP,  0.0);
   double Lm023   = LevelPrice(zeroP, oneP, -0.23);
   double Lm0382  = LevelPrice(zeroP, oneP, -0.382);
   double Lm052   = LevelPrice(zeroP, oneP, -0.52);
   double Lm1     = LevelPrice(zeroP, oneP, -1.0);

   // ATR stops (opsional)
   double atrPts=0;
   double SL=0, TP=0;
   bool atrOK = (UseATRStops && GetATR(atrPts));

   int placedBuy=0, placedSell=0;

   if(bias > 0) // BUY ONLY
   {
      ShowBiasText(grpTag, "UP (BUY ONLY)", ColBuy);

      // prioritas: B1@0 lalu B3@23 (maksimal sesuai input)
      if(placedBuy < MaxOrdersPerGroupPerSide)
      {
         CalcStops(true, L0, atrPts, atrOK, Lm0382, L0382, L052, Lm052, SL, TP);
         if(PlacePending(true, L0, SL, TP, "B1@0", grpTag)) placedBuy++;
      }
      if(placedBuy < MaxOrdersPerGroupPerSide)
      {
         CalcStops(true, L023, atrPts, atrOK, Lm0382, L0382, L052, Lm052, SL, TP);
         if(PlacePending(true, L023, SL, TP, "B3@23", grpTag)) placedBuy++;
      }
   }
   else if(bias < 0) // SELL ONLY
   {
      ShowBiasText(grpTag, "DOWN (SELL ONLY)", ColSell);

      if(placedSell < MaxOrdersPerGroupPerSide)
      {
         CalcStops(false, L0, atrPts, atrOK, Lm0382, L0382, L052, Lm052, SL, TP);
         if(PlacePending(false, L0, SL, TP, "S1@0", grpTag)) placedSell++;
      }
      if(placedSell < MaxOrdersPerGroupPerSide)
      {
         CalcStops(false, L023, atrPts, atrOK, Lm0382, L0382, L052, Lm052, SL, TP);
         if(PlacePending(false, L023, SL, TP, "S3@23", grpTag)) placedSell++;
      }
   }
   else // SIDEWAYS & allowed
   {
      ShowBiasText(grpTag, "SIDE (BUY+SELL)", ColMid);

      if(placedBuy < MaxOrdersPerGroupPerSide)
      {
         CalcStops(true, L023, atrPts, atrOK, Lm0382, L0382, L052, Lm052, SL, TP);
         if(PlacePending(true, L023, SL, TP, "B@23", grpTag)) placedBuy++;
      }
      if(placedSell < MaxOrdersPerGroupPerSide)
      {
         CalcStops(false, L023, atrPts, atrOK, Lm0382, L0382, L052, Lm052, SL, TP);
         if(PlacePending(false, L023, SL, TP, "S@23", grpTag)) placedSell++;
      }
   }

   // (Opsional) garis referensi
   if(DrawLevels)
   {
      HLine(grpTag+"_L1",    L1,     ColMid);
      HLine(grpTag+"_L052",  L052,   ColMid);
      HLine(grpTag+"_L023",  L023,   ColMid);
      HLine(grpTag+"_L0",    L0,     ColZero);
      HLine(grpTag+"_Lm023", Lm023,  ColMid);
      HLine(grpTag+"_Lm0382",Lm0382, ColMid);
   }
}

//================= SCHEDULER =================//
void TryPlaceForGroup(GroupSpec &g, datetime &lastPlacedRef)
{
   if(!g.enabled) return;

   datetime nowUTC = TimeGMT();
   MqlDateTime t; TimeToStruct(nowUTC, t);

   if(t.hour != g.hh0 || t.min != g.mm0) return;

   // sekali per hari per grup
   MqlDateTime d=t; d.hour=0; d.min=0; d.sec=0;
   datetime todayUTC = StructToTime(d);
   if(lastPlacedRef == todayUTC) return;

   // Baca anchors
   datetime t0UTC = MakeTodayUTC(g.hh0, g.mm0);
   datetime t1UTC = PriorSameTimeUTC(g.hh1, g.mm1, t0UTC);

   double p0=0, p1=0;
   if(!GetOpenAtUTC(t0UTC, p0) || !GetOpenAtUTC(t1UTC, p1))
   {
      Print(g.tag, ": gagal baca anchor");
      return;
   }

   int bias = MarketBias(p0, p1);
   PlaceSchemeOrders(p0, p1, g.tag, bias);

   lastPlacedRef = todayUTC;
}
