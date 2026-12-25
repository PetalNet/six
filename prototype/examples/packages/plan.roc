# Packages of projects that have no plan of their own, each built from a pinned
# commit. This directory stands for a repository, which other plans can use with
# `Package.use`.
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

import Lua
import pf.Package
import pf.Plan

exports : List(Package)
exports = [Lua.interpreter]

plan : Plan
plan = { exports: exports, outputs: [Lua.program] }
