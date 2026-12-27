#!/bin/bash
# extra options for older Verilator versions: they accept delayed assignments to arrays in a loop only if the loop is unrolled
verilator --version | awk '{ split($2, v, "."); if (v[1] == 5 && v[2] < 40) print "--unroll-count 8192 --unroll-stmts 4000000" }'
