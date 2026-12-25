# the order book and the Binance message examples
$OUT/bin/example-orderbook >o 2>&1; grep -q 50000 o; $OUT/bin/example-binance >b 2>&1; grep -q "Best Bid: 50000.5" b
