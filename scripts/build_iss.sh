#!/bin/bash
cd $(dirname $0)/.. && mkdir -p build && make -s third_party/softfloat/softfloat.a && g++ -O2 -march=native -std=c++17 -DSOFTFLOAT_FAST_INT64 -DLITTLEENDIAN -Ithird_party/softfloat/include -Isim sim/iss_main.cpp third_party/softfloat/softfloat.a -o build/iss
