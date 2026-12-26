# A full-source bootstrap: a C++ compiler and a shell from a seed of 181 bytes
# that a person can check by hand. README.md has the stages.
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

import LiveBootstrap
import Distfiles
import Make
import Mes
import Oils
import Stage0
import Steps
import Tcc
import pf.Plan

plan : Plan
plan = { outputs: Stage0.builds.concat(LiveBootstrap.builds).concat(Mes.builds).concat(Tcc.builds).concat(Make.builds).concat(Distfiles.builds).concat(Steps.builds).concat(Oils.builds) }
