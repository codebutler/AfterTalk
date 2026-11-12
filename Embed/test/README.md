# Two-station proof

`two-stations.mjs` instantiates `AfterTalkEmbed.wasm` twice under Node's WASI
and joins the two instances with a small Ethernet switch:

- **S** runs the AFP server. Its volumes ("Shared", and "Locked", read-only)
  live in memory in this script, which answers the module's volume calls.
- **C** runs the AFP client: NBP discover, FPGetSrvrInfo, guest login, list
  volumes, open, enumerate, read (one ATP packet and many), write, rename,
  delete, a missing file, writes refused by a read-only fork and volume.
- A fake classic Mac then sends a Chooser-shaped `=:AFPServer@*` lookup and S
  must answer by unicast; a hostile station floods C's discovery; S takes a
  20 000-frame flood while idle and a 600-lookup burst while serving; the
  server restarts and a reopened C finds it again.

It asserts the module's exact import and export lists first. Run it through
`Embed/build.sh`, or directly:

    node Embed/test/two-stations.mjs AfterTalkEmbed.wasm   # AT_LOG=0..4

The script never calls into a module from inside one of its imports, and
answers volume calls on a later turn, as an asynchronous host would.
