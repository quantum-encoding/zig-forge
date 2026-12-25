# a script runs to its end, and what one throws is reported
echo 'if ([1,2,3].map(x => x ** 2).join() !== "1,4,9") throw new Error("wrong")' > a.js; $OUT/bin/zig-js-run a.js 2>&1 | tee o; ! grep Throw o
echo 'throw 1' > b.js; $OUT/bin/zig-js-run b.js >o 2>&1 || true; grep -q 'Throw: 1' o
