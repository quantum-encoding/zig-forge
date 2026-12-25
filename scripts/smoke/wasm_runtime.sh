# runs a module assembled by hand: _start returns; info and validate accept it, a cut file is refused
python3 -c 'open("a.wasm","wb").write(bytes.fromhex("0061736d01000000"+"010401600000"+"03020100"+"070a01065f73746172740000"+"0a040102000b"))'
w=$OUT/bin/wasm; $w validate a.wasm; $w info a.wasm; $w run a.wasm
head -c 20 a.wasm > cut.wasm; ! $w validate cut.wasm
