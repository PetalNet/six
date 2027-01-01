#!/bin/bash
here=$(cd "$(dirname "$0")" && pwd); . <(sed -n '/^here=/p;/^run()/,/^}/p' "$here/cases.sh")
"$@"
echo done
