# pabx_roq

RTP over QUIC (RoQ, [draft-ietf-avtcore-rtp-over-quic-14](https://datatracker.ietf.org/doc/draft-ietf-avtcore-rtp-over-quic/))
media legs for dart_pabx, on [dart-quiche](../../../dart-quiche)'s
`RoqSession`.

`RoqLeg` turns a `RelayLeg`'s RTP port into a QUIC server (ALPN `roq-14`)
for one party: the party dials it (`a=setup:active`), pinning the PBX's
self-signed certificate by the `a=fingerprint` in the SDP it got
(`RoqIdentity`), and must present the certificate its own SDP named
(mutual TLS). All of the party's streams share the connection, one flow
each (`addFlow`, flow = `m=` index), RTP and RTCP of a stream on its flow,
relayed like any other media; the leg follows the party across address
changes (connection migration). The media engine (`pabx_media_engine`) creates
these legs for `QUIC/RTP/AVP` parties and for extensions with
`srtp: roq`.
