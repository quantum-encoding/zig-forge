"""One libtorrent DHT node for interop.py: python3 -I lt_dht.py IP [NODE_IP:PORT ...] [--put TEXT | --put-signed TEXT | --get HEX | --get-signed HEX] [--salt TEXT]"""
import sys, time
import libtorrent as lt

# The key pair of BEP 44's test vectors.
SECRET = bytes.fromhex("e06d3183d14159228433ed599221b80bd0a5ce8352e4bdf0262f76786ef1c74db7e7a9fea2c0eb269d61e3b38e450a22e754941ac78479d6c54e1faf6037881d")
PUBLIC = bytes.fromhex("77ff84905a91936367c01360803104f92432fcd904a43511876df5cdf3e7e548")

ip = sys.argv[1]
rest = sys.argv[2:]
options = {}
nodes = []
while rest:
    a = rest.pop(0)
    if a.startswith("--"):
        options[a[2:]] = rest.pop(0)
    else:
        nodes.append(a)
s = lt.session({
    "listen_interfaces": ip + ":6881", "enable_dht": True, "dht_bootstrap_nodes": "", "enable_lsd": False, "enable_upnp": False, "enable_natpmp": False,
    "dht_restrict_routing_ips": False, "dht_restrict_search_ips": False,
    "alert_mask": lt.alert.category_t.dht_notification | lt.alert.category_t.error_notification | lt.alert.category_t.status_notification,
})
for a in nodes:
    s.add_dht_node((a.split(":")[0], int(a.split(":")[1])))
salt = options.get("salt", "").encode()
asked = 0
said = None
while True:
    n = s.status().dht_nodes
    if n and time.time() - asked > 5:
        asked = time.time()
        if "put" in options:
            print("target", s.dht_put_immutable_item(options["put"]), flush=True)
        elif "put-signed" in options:
            s.dht_put_mutable_item(SECRET, PUBLIC, options["put-signed"].encode(), salt)
        elif "get" in options:
            s.dht_get_immutable_item(lt.sha1_hash(bytes.fromhex(options["get"])))
        elif "get-signed" in options:
            s.dht_get_mutable_item(bytes.fromhex(options["get-signed"]), salt)
    for a in s.pop_alerts():
        kind = type(a).__name__
        if kind in ("dht_immutable_item_alert", "dht_mutable_item_alert"):
            print("item", a.item, flush=True)
        elif kind == "dht_announce_alert" or "put" in kind or "error" in kind or "failed" in kind:
            print(kind, a.message(), flush=True)
    if n != said:
        said = n
        print("nodes", n, flush=True)
    time.sleep(0.2)
