# cerberus

An experiment: can a neural network tell which ranges of numbers hold the match for a SplitMix64 hash, so that a
search can skip the others? **Here it could not.** The trained model is right about half the time, which is chance, and in the test search it
skipped nothing.

The scripts remain as an example of a search in JAX on a GPU or TPU:

```sh
python hydra_tpu.py --benchmark
python hydra_tpu.py --start 0 --end 100000000 --target 1a1748ed9190d81e --no-guided
```

`train_v2.py` trains the model, `cerberus.py` is the first version, in TensorFlow.
[V2_ANALYSIS.md](V2_ANALYSIS.md) has the results, [TPU_SETUP.md](TPU_SETUP.md) how to use a TPU on Google Cloud.
