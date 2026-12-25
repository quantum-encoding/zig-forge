# candles written from CSV come back in a range query
python3 -c 'print("timestamp,open,high,low,close,volume");[print(f"{1700000000+60*i},{100+i}.5,{101+i},{99+i},{100+i}.25,{1000+i}") for i in range(500)]' > c.csv
t=$OUT/bin/tsdb; $t write BTC c.csv; $t info BTC; $t query BTC 1700000060 1700000300 > q
python3 -c 'print("timestamp,open,high,low,close,volume");[print(f"{1700000000+60*i},{100+i}.50,{101+i}.00,{99+i}.00,{100+i}.25,{1000+i}.00") for i in range(1,6)]' | diff - q
