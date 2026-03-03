#property strict
#property version   "2.8"
#property description "RedDragon SMART AGGRESSIVE v2.8 - EMA/RSI momentum EA with ATR risk and trailing management"

// =========================
// Inputs
// =========================
input int      MagicNumber           = 2808;
input double   RiskPercent           = 2.0;    // Risk per trade (% of balance)
input bool     UseFixedLot           = false;
input double   FixedLot              = 0.10;
input double   MaxLot                = 5.00;
input int      MaxSpreadPoints       = 35;
input int      MaxOpenTrades         = 1;

input int      FastEMA               = 20;
input int      SlowEMA               = 50;
input int      RSIPeriod             = 14;
input double   RSIBuyThreshold       = 55.0;
input double   RSISellThreshold      = 45.0;
input int      ATRPeriod             = 14;
input double   ATRStopMultiplier     = 1.8;
input double   ATRTakeMultiplier     = 3.5;

input bool     UseBreakEven          = true;
input double   BreakEvenATRMult      = 1.2;
input bool     UseTrailingStop        = true;
input double   TrailATRMult          = 1.0;

input bool     UseSessionFilter      = true;
input int      StartHour             = 6;
input int      EndHour               = 21;

input bool     PrintDebug            = true;

// =========================
// Utility helpers
// =========================
int CountOpenTradesByMagic(const int magic)
{
   int count = 0;
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      if(!OrderSelect(i, SELECT_BY_POS, MODE_TRADES))
         continue;

      if(OrderSymbol() == Symbol() && OrderMagicNumber() == magic)
         count++;
   }
   return count;
}

bool IsSpreadAcceptable()
{
   int spreadPoints = (int)MarketInfo(Symbol(), MODE_SPREAD);
   return (spreadPoints <= MaxSpreadPoints);
}

bool IsSessionOpen()
{
   if(!UseSessionFilter)
      return true;

   int h = TimeHour(TimeCurrent());
   if(StartHour <= EndHour)
      return (h >= StartHour && h < EndHour);

   // Overnight session (e.g. 22 -> 6)
   return (h >= StartHour || h < EndHour);
}

bool IsNewBar()
{
   static datetime lastBarTime = 0;
   datetime currentBarTime = iTime(Symbol(), PERIOD_CURRENT, 0);

   if(currentBarTime == 0)
      return false;

   if(currentBarTime != lastBarTime)
   {
      lastBarTime = currentBarTime;
      return true;
   }

   return false;
}

double GetMinStopDistance()
{
   int stopLevel = (int)MarketInfo(Symbol(), MODE_STOPLEVEL);
   return stopLevel * Point;
}

bool BuildStops(const int type, const double stopDist, const double takeDist, double &slOut, double &tpOut)
{
   RefreshRates();

   double minStopDistance = GetMinStopDistance();
   double actualStopDist  = MathMax(stopDist, minStopDistance + (Point * 2));
   double actualTakeDist  = MathMax(takeDist, minStopDistance + (Point * 2));

   if(type == OP_BUY)
   {
      slOut = NormalizeDouble(Bid - actualStopDist, Digits);
      tpOut = NormalizeDouble(Bid + actualTakeDist, Digits);
      if((Bid - slOut) < minStopDistance || (tpOut - Bid) < minStopDistance)
         return false;
   }
   else if(type == OP_SELL)
   {
      slOut = NormalizeDouble(Ask + actualStopDist, Digits);
      tpOut = NormalizeDouble(Ask - actualTakeDist, Digits);
      if((slOut - Ask) < minStopDistance || (Ask - tpOut) < minStopDistance)
         return false;
   }
   else
   {
      return false;
   }

   return true;
}

double NormalizeLot(double lots)
{
   double minLot  = MarketInfo(Symbol(), MODE_MINLOT);
   double maxLotM = MarketInfo(Symbol(), MODE_MAXLOT);
   double lotStep = MarketInfo(Symbol(), MODE_LOTSTEP);

   lots = MathMax(lots, minLot);
   lots = MathMin(lots, MathMin(MaxLot, maxLotM));

   if(lotStep > 0)
      lots = MathFloor(lots / lotStep) * lotStep;

   return NormalizeDouble(lots, 2);
}

double ComputeRiskLot(const double stopDistancePrice)
{
   if(UseFixedLot)
      return NormalizeLot(FixedLot);

   if(stopDistancePrice <= 0.0)
      return NormalizeLot(FixedLot);

   double riskMoney = AccountBalance() * (RiskPercent / 100.0);
   double tickValue = MarketInfo(Symbol(), MODE_TICKVALUE);
   double tickSize  = MarketInfo(Symbol(), MODE_TICKSIZE);

   if(tickValue <= 0.0 || tickSize <= 0.0)
      return NormalizeLot(FixedLot);

   // Money risked per 1.0 lot for given stop distance
   double valuePerPriceUnit = tickValue / tickSize;
   double moneyPerLotAtStop = stopDistancePrice * valuePerPriceUnit;

   if(moneyPerLotAtStop <= 0.0)
      return NormalizeLot(FixedLot);

   double lots = riskMoney / moneyPerLotAtStop;
   return NormalizeLot(lots);
}

bool SendOrder(const int type, const double lots, const double sl, const double tp)
{
   RefreshRates();
   double price = (type == OP_BUY) ? Ask : Bid;
   int slippage = 5;

   int ticket = OrderSend(Symbol(), type, lots, price, slippage, sl, tp,
                          "RedDragon_SMART_AGGRESSIVE_v2_8", MagicNumber, 0,
                          (type == OP_BUY) ? clrLime : clrTomato);

   if(ticket < 0)
   {
      if(PrintDebug)
         Print("OrderSend failed. Err=", GetLastError(), " Type=", type, " Lots=", lots);
      return false;
   }

   if(PrintDebug)
      Print("Order opened ticket=", ticket, " type=", type, " lots=", lots,
            " sl=", DoubleToString(sl, Digits), " tp=", DoubleToString(tp, Digits));

   return true;
}

void ManagePositions(const double atr)
{
   if(atr <= 0.0)
      return;

   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      if(!OrderSelect(i, SELECT_BY_POS, MODE_TRADES))
         continue;

      if(OrderSymbol() != Symbol() || OrderMagicNumber() != MagicNumber)
         continue;

      if(OrderType() != OP_BUY && OrderType() != OP_SELL)
         continue;

      double openPrice = OrderOpenPrice();
      double currentSL = OrderStopLoss();
      double currentTP = OrderTakeProfit();
      int    type      = OrderType();
      double newSL     = currentSL;

      double breakEvenDistance = BreakEvenATRMult * atr;
      double trailDistance     = TrailATRMult * atr;

      RefreshRates();
      double minStopDistance = GetMinStopDistance();

      if(type == OP_BUY)
      {
         double profitDistance = Bid - openPrice;

         if(UseBreakEven && profitDistance >= breakEvenDistance)
         {
            double beSL = openPrice;
            if(currentSL < beSL)
               newSL = beSL;
         }

         if(UseTrailingStop && profitDistance > trailDistance)
         {
            double trailSL = Bid - trailDistance;
            if(trailSL > newSL)
               newSL = trailSL;
         }

         newSL = NormalizeDouble(newSL, Digits);
         if((Bid - newSL) < minStopDistance)
            newSL = Bid - minStopDistance;

         if(newSL > 0 && (currentSL <= 0 || newSL > currentSL + (Point * 2)))
         {
            if(!OrderModify(OrderTicket(), openPrice, newSL, currentTP, 0, clrYellow) && PrintDebug)
               Print("OrderModify BUY failed. Ticket=", OrderTicket(), " Err=", GetLastError());
         }
      }
      else if(type == OP_SELL)
      {
         double profitDistance = openPrice - Ask;

         if(UseBreakEven && profitDistance >= breakEvenDistance)
         {
            double beSL = openPrice;
            if(currentSL <= 0 || currentSL > beSL)
               newSL = beSL;
         }

         if(UseTrailingStop && profitDistance > trailDistance)
         {
            double trailSL = Ask + trailDistance;
            if(newSL <= 0 || trailSL < newSL)
               newSL = trailSL;
         }

         newSL = NormalizeDouble(newSL, Digits);
         if((newSL - Ask) < minStopDistance)
            newSL = Ask + minStopDistance;

         if(newSL > 0 && (currentSL <= 0 || newSL < currentSL - (Point * 2)))
         {
            if(!OrderModify(OrderTicket(), openPrice, newSL, currentTP, 0, clrYellow) && PrintDebug)
               Print("OrderModify SELL failed. Ticket=", OrderTicket(), " Err=", GetLastError());
         }
      }
   }
}

bool GetSignal(bool &buySignal, bool &sellSignal, double &atrOut)
{
   buySignal = false;
   sellSignal = false;
   atrOut = iATR(Symbol(), PERIOD_CURRENT, ATRPeriod, 1);

   if(atrOut <= 0.0)
      return false;

   double emaFast1 = iMA(Symbol(), PERIOD_CURRENT, FastEMA, 0, MODE_EMA, PRICE_CLOSE, 1);
   double emaSlow1 = iMA(Symbol(), PERIOD_CURRENT, SlowEMA, 0, MODE_EMA, PRICE_CLOSE, 1);
   double emaFast2 = iMA(Symbol(), PERIOD_CURRENT, FastEMA, 0, MODE_EMA, PRICE_CLOSE, 2);
   double emaSlow2 = iMA(Symbol(), PERIOD_CURRENT, SlowEMA, 0, MODE_EMA, PRICE_CLOSE, 2);

   double rsi1 = iRSI(Symbol(), PERIOD_CURRENT, RSIPeriod, PRICE_CLOSE, 1);

   bool bullCross = (emaFast2 <= emaSlow2 && emaFast1 > emaSlow1);
   bool bearCross = (emaFast2 >= emaSlow2 && emaFast1 < emaSlow1);

   buySignal  = (bullCross && rsi1 >= RSIBuyThreshold);
   sellSignal = (bearCross && rsi1 <= RSISellThreshold);

   return true;
}

int OnInit()
{
   if(PrintDebug)
      Print("RedDragon_SMART_AGGRESSIVE_v2_8 initialized on ", Symbol(), " / TF=", Period());
   return(INIT_SUCCEEDED);
}

void OnTick()
{
   if(Bars < MathMax(SlowEMA, ATRPeriod) + 10)
      return;

   if(!IsSessionOpen() || !IsSpreadAcceptable())
      return;

   double atr = 0.0;
   bool buySignal = false;
   bool sellSignal = false;

   if(!GetSignal(buySignal, sellSignal, atr))
      return;

   ManagePositions(atr);

   // Open new trades once per completed bar to avoid duplicated entries on fast ticks.
   if(!IsNewBar())
      return;

   int openTrades = CountOpenTradesByMagic(MagicNumber);
   if(openTrades >= MaxOpenTrades)
      return;

   double stopDist = ATRStopMultiplier * atr;
   double takeDist = ATRTakeMultiplier * atr;
   if(stopDist <= 0.0 || takeDist <= 0.0)
      return;

   double lots = ComputeRiskLot(stopDist);
   if(lots <= 0.0)
      return;

   if(buySignal && !sellSignal)
   {
      double sl = 0.0;
      double tp = 0.0;
      if(BuildStops(OP_BUY, stopDist, takeDist, sl, tp))
         SendOrder(OP_BUY, lots, sl, tp);
      else if(PrintDebug)
         Print("BUY stop/take levels invalid for current broker stop-level settings.");
   }
   else if(sellSignal && !buySignal)
   {
      double sl = 0.0;
      double tp = 0.0;
      if(BuildStops(OP_SELL, stopDist, takeDist, sl, tp))
         SendOrder(OP_SELL, lots, sl, tp);
      else if(PrintDebug)
         Print("SELL stop/take levels invalid for current broker stop-level settings.");
   }
}
