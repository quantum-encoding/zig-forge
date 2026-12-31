# zig_flight

Cockpit displays for the X-Plane 12 flight simulator, drawn in a terminal. It gets its data from the simulator's
own Web API and can record a flight and play it back. For the simulator only, never for real flight.

```sh
zig build
./zig-out/bin/zig-flight                                       # X-Plane on this machine, port 8086
./zig-out/bin/zig-flight --host 192.168.1.20 --aircraft cessna172
./zig-out/bin/zig-flight --record flight.zflt
./zig-out/bin/zig-flight --play flight.zflt                    # without X-Plane
```

`--aircraft` sets the limits for the warnings: `jet` (default), `cessna172` or `transport`.

| Key | |
|---|---|
| `1` to `5` | Flight display, navigation, engines, flight management, status |
| `a` | Autopilot on or off |
| `h` / `H` | Heading up / down by 1 |
| `v` / `V` | Altitude up / down by 100 |
| `s` / `S` | Speed up / down by 1 |
| `w` / `W` | Vertical speed up / down by 100 |
| `q` | Quit |

It warns of overspeed, bank angle, descent rate and low fuel, and calls out the radio altitude.

## Library

`src/lib.zig` holds the parts: the X-Plane client, the calculators for wind, turns, descent, density altitude, fuel,
navigation, performance and approach, and the pages. `src/display/fb_backend.zig` draws on a Linux framebuffer;
`zig-flight` does not use it. `zig-flight-dump` (`zig build run-dump`) prints the values as they come.

`zig build test` runs the tests. [zig_flight_mfd_spec.md](zig_flight_mfd_spec.md) is the design.

## License

MIT License. QUANTUM ENCODING LTD, info@quantumencoding.io
