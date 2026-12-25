# reads a WAV written by Python
# os: linux
python3 -c 'import wave,math,struct;w=wave.open("a.wav","wb");w.setnchannels(2);w.setsampwidth(2);w.setframerate(44100);w.writeframes(b"".join(struct.pack("<hh",*[int(9000*math.sin(i/20))]*2) for i in range(44100)))'
$OUT/bin/audio-forge info a.wav 2>&1 | tee o; grep -q 44100 o; timeout 20 $OUT/bin/audio-forge play a.wav --device null --eq bass
