# Mutation tests

Each mutation breaks one rule in a copy of the sources and runs the committed vectors, streams and
containers (the same files and expectations as `zig build test`) until one check turns red:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig WORKDIR      # from programs/zig_video
```

The first full run is in progress; its table goes here.
