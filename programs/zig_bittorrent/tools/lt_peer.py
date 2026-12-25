"""One libtorrent peer for interop.py: python3 -I lt_peer.py seed|get TORRENT|MAGNET DIR IP [PEER_IP:PORT ...]"""
import sys, time
import libtorrent as lt

role, what, where, ip = sys.argv[1:5]
options = [a for a in sys.argv[5:] if a.startswith("--")]
peers = [a for a in sys.argv[5:] if not a.startswith("--")]
nodes = [a[6:] for a in options if a.startswith("--dht=")]
s = lt.session({
    "listen_interfaces": ip + ":6881", "enable_dht": bool(nodes), "dht_bootstrap_nodes": ",".join(nodes), "dht_restrict_routing_ips": False, "dht_restrict_search_ips": False, "enable_lsd": False, "enable_upnp": False, "enable_natpmp": False,
    "enable_outgoing_utp": "--utp" in options, "enable_incoming_utp": "--utp" in options,
    "enable_outgoing_tcp": "--utp" not in options, "enable_incoming_tcp": "--utp" not in options,
    "disable_hash_checks": "--believe" in options,
    "allow_multiple_connections_per_ip": True, "alert_mask": lt.alert.category_t.all_categories if "--debug" in options else lt.alert.category_t.error_notification,
})
if what.startswith("magnet:"):
    p = lt.parse_magnet_uri(what)
else:
    p = lt.add_torrent_params()
    p.ti = lt.torrent_info(what)
p.save_path = where
p.flags &= ~(lt.torrent_flags.auto_managed | lt.torrent_flags.paused)
if "--believe" in options:
    p.flags |= lt.torrent_flags.seed_mode
h = s.add_torrent(p)
for a in peers:
    host, port = a.rsplit(":", 1)
    h.connect_peer((host, int(port)))
told = False
while True:
    for a in s.pop_alerts():
        print(type(a).__name__, a.message(), file=sys.stderr, flush=True)
    st = h.status()
    if st.is_seeding and not told:
        told = True
        print("complete", flush=True)
        if role == "get" and "--stay" not in options:
            # Until it is on the disk.
            s.pause()
            time.sleep(0.5)
            break
    time.sleep(0.05)
