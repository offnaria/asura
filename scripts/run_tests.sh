#!/bin/bash
# runs the official riscv-tests on the RTL in lock-step with the reference model
cd $(dirname $0)/../build; PAT=${1:-.}; CYC=${2:-300000}
ls rvtests | grep -E "$PAT" | xargs -P 2 -I{} sh -c './sim/Vcore -q -c '$CYC' rvtests/{} > /tmp/rt_{}.log 2>&1 && echo PASS {} || echo FAIL {}' > /tmp/rt_result.txt
echo "pass=$(grep -c PASS /tmp/rt_result.txt) fail=$(grep -c FAIL /tmp/rt_result.txt)"; grep FAIL /tmp/rt_result.txt | sed 's/FAIL //' | tr '\n' ' ' | cut -c1-1500; echo
