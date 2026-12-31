# mempool_sniffer

A C library that connects to one Bitcoin node and reports the unconfirmed transactions that the node announces.
It only listens and asks: it sends no transactions and holds no keys.

```sh
zig build core           # zig-out/lib/libmempool_sniffer_core.a
zig build test-core test-bitcoin
```

```c
#include "mempool_sniffer_core.h"

MS_Sniffer *s = ms_sniffer_create("192.0.2.10", 8333);   // a node's IPv4 address
ms_sniffer_set_tx_callback(s, on_transaction, NULL);
ms_sniffer_start(s);                                     // returns at once
/* ... */
ms_sniffer_stop(s);
ms_sniffer_destroy(s);
```

Large transactions are marked; `ms_set_whale_threshold` sets from which amount, 0.1 BTC by default. There are also
steps for `macos`, `ios` and `android`, and `all`.

A node can leave out transactions or make them up. Do not take a report as proof of a payment. The parser's tests and
what they compare with are in [MEMPOOL_SNIFFER_CORE_STATUS.md](MEMPOOL_SNIFFER_CORE_STATUS.md).
