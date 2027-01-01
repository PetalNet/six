app [choose] { pf: platform "https://github.com/PetalNet/six/releases/download/0.2.0/EFUQzNyEf1VSh7eNwLW1Zh4VxBrgHJSiyfSD2ag9VTjW.tar.zst" }

import Graph

# The Cargo library: Six sends it a request and the files the request names,
# and it answers with steps.
choose : Str -> Str
choose = |request| Graph.answer(request)
