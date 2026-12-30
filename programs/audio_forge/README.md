# audio_forge

A WAV player for the Linux command line, and a small Zig library behind it: a WAV decoder, a 10-band equaliser,
a lock-free ring buffer and output through ALSA.

```sh
zig build -Doptimize=ReleaseFast        # Linux, with the ALSA development files (libasound2-dev)
./zig-out/bin/audio-forge info track.wav
./zig-out/bin/audio-forge play track.wav --eq bass
./zig-out/bin/audio-forge devices
```

| Option of `play` | |
|---|---|
| `--device NAME` | ALSA device, such as `hw:0` (`default`) |
| `--eq PRESET` | `flat`, `bass`, `treble`, `vocal`, `electronic`, `rock`, `jazz` or `classical` |

It reads PCM with 8, 16, 24 or 32 bits and floating point with 32 or 64 bits.

## Limits

- WAV only: no FLAC, no MP3. ALSA only: no PipeWire or JACK output of its own.
- No resampling: the device must accept the sample rate of the file.
- `--buffer`, which the help names, has no effect.

`zig build test` runs the tests, `zig build bench` measures the speed on your machine. [ARCHITECTURE.md](ARCHITECTURE.md)
is the design; it also covers parts that are not written.

## License

MIT License - QUANTUM ENCODING LTD
