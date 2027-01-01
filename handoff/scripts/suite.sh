#!/bin/bash
# Run the slower checks one after another; results go to /tmp/suite.log.
cd "$(dirname "$0")/../../.."
export TMPDIR=$PWD/.amp/in/orb-backup PATH=$PWD/.amp/in/orb-backup/sdk:$PATH
{
  for t in lock update live; do python3 tests/$t.py > /tmp/suite-$t.log 2>&1; echo "$t exit $?"; done
  HOME=$TMPDIR/self .six/six build > /tmp/suite-self.log 2>&1; echo "self exit $?"; tail -2 /tmp/suite-self.log
  echo finished
} > /tmp/suite.log 2>&1
