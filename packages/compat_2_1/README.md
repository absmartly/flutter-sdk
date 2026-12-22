Code written against the published `absmartly_sdk` 2.1.2 API (its README,
deep imports, and `implements`/`extends` of its public classes), without the
members 3.0 removed. CI compiles and runs it against this repository, so the
rest of the 2.x API stays source compatible. Do not update it for new APIs.
[`MIGRATING.md`](../../MIGRATING.md) lists the removed members.

The explicit context, ABSmartly config, model, client, client-config,
context-config and audience-matcher implementations mirror the 2.1.2 instance
interfaces (git `fe9d73b`) that 3.0 keeps, without `noSuchMethod`, so adding an
instance member to any of them breaks the compile gate.
