# Mutation tests

Each mutation breaks one rule in a scratch copy of the source and runs `zig build suite` there, or
`zig build ke` for `src/ke.zig`.
Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig <scratch dir>
```

Recorded 25 December 2026 with the patched forge Zig 0.17.0. The first run found five survivors
(`wire-zero`, `poll-override`, `select-midpoint-count`, `frequency-error`, `discipline-step-later`);
each got a test. Later survivors that got one: `nts-no-id`, `nts-size`, `rough-first`, `live-plain`.
The last led to a defect, now `live-postponed`: polls without keys kept putting off the attempt at new
ones. The table is one run of all 81.

| mutation | file | result | tests red |
|---|---|---|---|
| `era-floor`: times before the floor are read as 136 years later | `src/time.zig` | red | 2: a time before the floor is refused, not read as 136 years later; answers no time may be taken from |
| `era-epoch`: the 1900 epoch is a day off | `src/time.zig` | red | 3: RFC 5905 figure 4: eras of historic dates; an answer from chronyd: header, origin check and offset; timestamps after 7 February 2036 resolve into era 1, whatever the local clock says |
| `wire-origin`: the origin timestamp is not compared | `src/client.zig` | red | 2: a forged kiss-o'-death with the wrong origin does nothing; an answer with the wrong origin is ignored and the real one still counts |
| `wire-origin-consumes`: a wrong origin cancels the outstanding request | `src/client.zig` | red | 1: an answer with the wrong origin is ignored and the real one still counts |
| `wire-replay`: an accepted answer leaves the request outstanding | `src/client.zig` | red | 1: a good answer is taken once |
| `wire-mode`: mode and version are not checked | `src/client.zig` | red | 1: packets that are not version 4 server answers are ignored |
| `wire-leap`: an unsynchronized server is believed | `src/client.zig` | red | 1: answers no time may be taken from |
| `wire-stratum`: stratum 16 is believed | `src/client.zig` | red | 1: answers no time may be taken from |
| `wire-zero`: zero server timestamps are used | `src/client.zig` | red | 1: answers no time may be taken from |
| `wire-held-negative`: a server may send before it received | `src/client.zig` | red | 1: answers no time may be taken from |
| `wire-held-long`: a server may hold a request longer than the round trip | `src/client.zig` | red | 1: answers no time may be taken from |
| `wire-reference`: the reference time may be later than the answer | `src/client.zig` | red | 1: answers no time may be taken from |
| `wire-root`: any root dispersion is accepted | `src/client.zig` | red | 1: answers no time may be taken from |
| `offset-sign`: offset uses T3 twice | `src/client.zig` | red | 6: a 50 ppm oscillator is learnt, and the clock is slewed, never stepped again; a third of the packets lost still synchronizes; after a rough step the first good estimate still steps; boot with a clock at 1970: one step, then the right time; booting across the 2036 era change; one lying server of four, by a second or by twenty years, moves nothing |
| `nonce-fixed`: the transmit timestamp is constant | `src/client.zig` | red | 1: requests carry nothing but a fresh random nonce |
| `kiss-deny`: DENY does not stop polling | `src/client.zig` | red | 3: RATE lengthens the interval every time and stops the burst; DENY and RSTR end it; polling is polite; silencing the honest servers does not hand the clock to two liars |
| `kiss-rate`: RATE does not lengthen the interval | `src/client.zig` | red | 2: RATE lengthens the interval every time and stops the burst; DENY and RSTR end it; polling is polite |
| `kiss-rate-burst`: RATE does not delay the next request | `src/client.zig` | red | 1: RATE lengthens the interval every time and stops the burst; DENY and RSTR end it |
| `poll-unreachable`: a silent server is polled as often as ever | `src/client.zig` | red | 1: polling is polite |
| `poll-override`: a new interval overrides what RATE asked for | `src/client.zig` | red | 1: RATE lengthens the interval every time and stops the burst; DENY and RSTR end it |
| `quorum-configured`: the majority is counted among answering servers only | `src/client.zig` | red | 3: one lying server of four, by a second or by twenty years, moves nothing; silencing the honest servers does not hand the clock to two liars; two colluding liars of four: no majority, the clock is left alone |
| `quorum-denied`: servers that refused us do not count as configured | `src/client.zig` | red | 1: silencing the honest servers does not hand the clock to two liars |
| `select-majority`: half is a majority | `src/select.zig` | red | 3: a rough estimate needs a majority, the end of the burst and an error far beyond its bound; selection agrees with chronyd on who has the majority and what the time is; two colluding liars of four: no majority, the clock is left alone |
| `select-min-agree`: min_agree is ignored | `src/select.zig` | red | 4: one lying server of four, by a second or by twenty years, moves nothing; selection agrees with chronyd on who has the majority and what the time is; silencing the honest servers does not hand the clock to two liars; two colluding liars of four: no majority, the clock is left alone |
| `select-midpoints`: falsetickers are averaged in | `src/select.zig` | red | 2: one lying server of four, by a second or by twenty years, moves nothing; two colluding liars of four: no majority, the clock is left alone |
| `select-midpoint-count`: midpoints outside the interval are not counted | `src/select.zig` | red | 1: RFC 5905 section 11.2.1: the interval contains the midpoint of every truechimer |
| `filter-delay`: the newest sample wins, not the quickest | `src/filter.zig` | red | 1: the filter takes the sample with the shortest round trip, and jitter around it |
| `filter-age`: error bounds do not grow with age | `src/filter.zig` | red | 1: error bounds of an old sample grow by 15 ppm |
| `filter-empty`: empty stages count for nothing | `src/filter.zig` | red | 3: RFC 5905 section 10: dispersion of an empty, filling and full filter; a rough estimate needs a majority, the end of the burst and an error far beyond its bound; after a rough step the first good estimate still steps |
| `frequency-carry`: the learnt frequency is not used to carry samples forward | `src/client.zig` | red | 1: a 50 ppm oscillator is learnt, and the clock is slewed, never stepped again |
| `frequency-error`: a badly known slope is used | `src/frequency.zig` | red | 1: a frequency is reported only when the line fits |
| `discipline-bound`: no sanity bound after boot | `src/discipline.zig` | red | 2: after boot a majority that turns absurd is refused; after the first update an offset over the threshold is slewed, not stepped |
| `discipline-step-later`: large offsets are stepped after boot too | `src/discipline.zig` | red | 1: after the first update an offset over the threshold is slewed, not stepped |
| `discipline-poll`: the interval never grows | `src/discipline.zig` | red | 1: a 50 ppm oscillator is learnt, and the clock is slewed, never stepped again |
| `guard-bound`: the privileged side allows any number of large steps | `src/discipline.zig` | red | 2: the clock process does what it is asked within its bounds and nothing else; the guard: one free step, then only bounded ones, never outside the window |
| `guard-floor`: the privileged side sets times before the floor | `src/discipline.zig` | red | 2: the clock process does what it is asked within its bounds and nothing else; the guard: one free step, then only bounded ones, never outside the window |
| `drift-range`: any drift file value is taken | `src/discipline.zig` | red | 1: drift files |
| `field-min`: short extension fields are accepted | `src/packet.zig` | red | 1: extension fields: lengths are checked |
| `field-overrun`: an extension field may pass the end | `src/packet.zig` | red | 4: chronyd's answer with any byte changed is refused and changes nothing; extension fields: lengths are checked; random and mutated NTS input never crashes; random and mutated answers never crash the client |
| `keeper-slew`: the clock process slews by any amount | `src/keeper.zig` | red | 1: the clock process does what it is asked within its bounds and nothing else |
| `keeper-frequency`: the clock process takes any frequency | `src/keeper.zig` | red | 1: the clock process does what it is asked within its bounds and nothing else |
| `keeper-step`: the clock process steps without asking the guard | `src/keeper.zig` | red | 1: the clock process does what it is asked within its bounds and nothing else |
| `config-host`: any characters pass as a host name | `src/config.zig` | red | 3: configuration files; key establishment answers that must be refused; servers on the command line |
| `config-root`: the network process may be configured to stay root | `src/config.zig` | red | 1: configuration files |
| `config-poll`: a poll interval below the polite floor is accepted | `src/config.zig` | red | 1: configuration files |
| `nts-unique-id`: the unique identifier is not compared | `src/nts.zig` | red | 1: chronyd's NTS NAK is a kiss, and only for the request it answers |
| `nts-no-id`: an answer without a unique identifier is taken | `src/nts.zig` | red | 1: an answer sealed with the right key but without the unique identifier is refused |
| `nts-tag`: a wrong authentication tag is ignored | `src/nts.zig` | red | 1: chronyd's answer with any byte changed is refused and changes nothing |
| `nts-direction`: requests are protected with the server's key | `src/nts.zig` | red | 8: a source with NTS takes nothing from unverified packets; an answer sealed with the right key but without the unique identifier is refused; chronyd's NTS NAK is a kiss, and only for the request it answers; chronyd's answer with any byte changed is refused and changes nothing; fields after the authenticator are not used; fuzz: protected answers; random and mutated NTS input never crashes; requests chronyd accepted, and its answers: cookies are made up to eight |
| `nts-associated`: the cookie is not covered by the authenticator | `src/nts.zig` | red | 8: a source with NTS takes nothing from unverified packets; an answer sealed with the right key but without the unique identifier is refused; chronyd's NTS NAK is a kiss, and only for the request it answers; chronyd's answer with any byte changed is refused and changes nothing; fields after the authenticator are not used; fuzz: protected answers; random and mutated NTS input never crashes; requests chronyd accepted, and its answers: cookies are made up to eight |
| `nts-unprotected`: an answer without an authenticator is taken | `src/nts.zig` | red | 2: chronyd's NTS NAK is a kiss, and only for the request it answers; chronyd's answer with any byte changed is refused and changes nothing |
| `nts-replay`: an answer is accepted twice | `src/nts.zig` | red | 1: requests chronyd accepted, and its answers: cookies are made up to eight |
| `nts-cookie-reuse`: a cookie is sent more than once | `src/nts.zig` | red | 9: a source with NTS takes nothing from unverified packets; an answer sealed with the right key but without the unique identifier is refused; chronyd's NTS NAK is a kiss, and only for the request it answers; chronyd's answer with any byte changed is refused and changes nothing; fields after the authenticator are not used; fuzz: protected answers; random and mutated NTS input never crashes; requests chronyd accepted, and its answers: cookies are made up to eight; requests with the largest cookies fit a datagram; without cookies there is none |
| `nts-placeholders`: lost cookies are not asked for again | `src/nts.zig` | red | 4: chronyd's NTS NAK is a kiss, and only for the request it answers; chronyd's answer with any byte changed is refused and changes nothing; requests chronyd accepted, and its answers: cookies are made up to eight; requests with the largest cookies fit a datagram; without cookies there is none |
| `nts-size`: a request may be larger than a datagram | `src/nts.zig` | red | 1: requests with the largest cookies fit a datagram; without cookies there is none |
| `nts-client`: an unverified answer counts for an NTS source | `src/client.zig` | red | 1: a source with NTS takes nothing from unverified packets |
| `nts-client-kiss`: an unverified kiss counts for an NTS source | `src/client.zig` | red | 1: a source with NTS takes nothing from unverified packets |
| `ke-critical`: unknown critical records are ignored | `src/nts.zig` | red | 1: key establishment answers that must be refused |
| `ke-trailing`: bytes after End of Message are ignored | `src/nts.zig` | red | 1: key establishment answers that must be refused |
| `ke-aead`: any algorithm the server names is taken | `src/nts.zig` | red | 1: key establishment answers that must be refused |
| `ke-warning`: warnings are ignored | `src/nts.zig` | red | 1: key establishment answers that must be refused |
| `ke-host`: any bytes pass as the server's name | `src/nts.zig` | red | 1: key establishment answers that must be refused |
| `ke-retry`: the retry interval does not grow | `src/nts.zig` | red | 1: RFC 8915: exporter inputs and retry intervals |
| `rough-none`: no rough estimate where the samples contradict each other | `src/client.zig` | red | 2: a raw clock that loses ticks still gets the year right; after a rough step the first good estimate still steps |
| `rough-always`: a rough estimate moves a clock that is nearly right | `src/client.zig` | red | 3: a rough estimate needs a majority, the end of the burst and an error far beyond its bound; a third of the packets lost still synchronizes; after a rough step the first good estimate still steps |
| `rough-burst`: a rough estimate does not wait for the burst | `src/client.zig` | red | 2: a rough estimate needs a majority, the end of the burst and an error far beyond its bound; after a rough step the first good estimate still steps |
| `rough-waiting`: a server that has no address yet holds up the rough estimate | `src/client.zig` | red | 1: a raw clock that loses ticks still gets the year right |
| `rough-quorum`: a rough estimate needs no majority | `src/client.zig` | red | 1: silencing the honest servers does not hand the clock to two liars |
| `rough-age`: an old rough sample is as good as a new one | `src/client.zig` | red | 1: a raw clock that loses ticks still gets the year right |
| `rough-newest`: the rough sample is the oldest | `src/filter.zig` | red | 1: two colluding liars of four: no majority, the clock is left alone |
| `rough-first`: a rough first step counts as the first good one | `src/discipline.zig` | red | 1: after a rough step the first good estimate still steps |
| `tls-alpn`: the protocol is not named to the server | `src/ke.zig` | red | 1: test.no keys from a server that is not the right one, or does not speak NTS |
| `tls-name`: the certificate may be for any name | `src/ke.zig` | red | 1: test.no keys from a server that is not the right one, or does not speak NTS |
| `tls-time`: certificates are not judged by the time given | `src/ke.zig` | red | 1: test.no keys from a server that is not the right one, or does not speak NTS |
| `tls-roles`: the two keys are exchanged | `src/ke.zig` | red | 1: test.keys, cookies, server and port from a whole exchange |
| `tls-label`: keys are exported under another label | `src/ke.zig` | red | 1: test.keys, cookies, server and port from a whole exchange |
| `tls-pieces`: an answer in pieces is not put together | `src/ke.zig` | red | 3: test.an answer without end is given up; test.answers that end early or say no; test.keys, cookies, server and port from a whole exchange |
| `tls-endless`: an answer without end is not given up as one | `src/ke.zig` | red | 1: test.an answer without end is given up |
| `tls-server`: the server the answer names is not used | `src/ke.zig` | red | 1: test.keys, cookies, server and port from a whole exchange |
| `tls-port`: the port the answer names is not used | `src/ke.zig` | red | 1: test.keys, cookies, server and port from a whole exchange |
| `tls-close`: the connection is left open | `src/ke.zig` | red | 1: test.keys, cookies, server and port from a whole exchange |

81 mutations, 81 red.

## Against chronyd

Rules of the program itself, each run through `tools/chrony_nts_query.py`:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig <scratch dir> --chronyd <path>
```

| mutation | file | result | tests red |
|---|---|---|---|
| `live-verify`: an answer that fails its authentication is used | `src/main.zig` | red | 1: no time from answers changed on their way |
| `live-required`: a server marked nts needs no authentication | `src/main.zig` | red | 1: no time from answers changed on their way |
| `live-plain`: without keys the server is asked in the clear | `src/main.zig` | red | 1: no request in the clear, also without keys |
| `live-postponed`: every poll without keys puts off the next attempt at them | `src/main.zig` | red | 1: time again after the server was away for a while |
| `live-fallback`: an NTS server is looked up without establishing keys | `src/main.zig` | red | 8: zntp query gets authenticated time from chronyd; no time from an untrusted certificate; no time under a name the certificate does not have; no time, and no plain NTP instead, without key establishment; the server chronyd names is asked instead; no time from answers changed on their way; time again after the server was away for a while; new keys after the server lost the old ones (NTS NAK) |
| `live-nak`: keys the server lost are kept | `src/main.zig` | red | 1: new keys after the server lost the old ones (NTS NAK) |
| `live-name`: the certificate is checked for another name than the configured one | `src/main.zig` | red | 1: no time under a name the certificate does not have |
| `live-named`: the server chronyd names is not asked | `src/main.zig` | red | 2: the server chronyd names is asked instead; no time from answers changed on their way |

8 mutations, 8 red.
