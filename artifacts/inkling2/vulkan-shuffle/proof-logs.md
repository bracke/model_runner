# Proof log storage

The original gzip logs were losslessly recompressed as XZ to keep each local evidence file under the unchanged
2,097,152-byte repository limit. No proof output was removed or altered. Decode with `xz -dc FILE.log.xz`.

| Stream | Original gzip SHA-256 | Decoded log SHA-256 |
| --- | --- | --- |
| control-proof.log | f00cf1af912ede7c0c7de5fa750711c2c8062345be11fcd04435573056ae83ed | 3a403a299609abb324f82f0d015df4488cd9bfdcb299e9b2b9e7c75611460c6d |
| shuffle-proof.log | fbb369a2c69dc5b533e0ec3fb8b0a618acc55087621b5824264d5fbe38a19217 | ec8327ccc4fcb636cd2d7042e785dc5d682b679962628ccfe98ca7277b26cacb |

The checksum inventory names the new compressed files. The original gzip hashes are retained above;
both decoded hashes were compared before replacing their working-tree representations.
Raw execution logs remain ignored build artifacts; the checksum and decoded-content identities are the
portable technical record.
