#!/usr/bin/env python3
"""python-zeroconf at 10.9.0.2: says what it finds, and registers a service (tools/avahi.py)."""
import socket
import time

from zeroconf import ServiceBrowser, ServiceInfo, ServiceStateChange, Zeroconf

TYPE = "_http._tcp.local."


def on_change(zeroconf, service_type, name, state_change):
    if state_change is ServiceStateChange.Removed:
        print("gone", name, flush=True)
    elif state_change is ServiceStateChange.Added:
        i = zeroconf.get_service_info(service_type, name, 3000)
        if i:
            print("found", name, i.server, i.port, i.parsed_addresses(), sorted(i.decoded_properties.items()), flush=True)


z = Zeroconf(interfaces=["10.9.0.2"])
ServiceBrowser(z, TYPE, handlers=[on_change])
z.register_service(ServiceInfo(TYPE, "From Python." + TYPE, addresses=[socket.inet_aton("10.9.0.2")], port=9000, properties={"k": "v"}, server="pybox.local."))
print("registered", flush=True)
time.sleep(60)
