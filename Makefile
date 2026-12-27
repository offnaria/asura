# ASURA: make sim | iss | demo | sw | run | test | random | stress | fpu | xinit | linux | web | page | regress
SF := third_party/softfloat
SFO := $(patsubst $(SF)/source/%.c,build/softfloat/%.o,$(wildcard $(SF)/source/*.c) $(wildcard $(SF)/source/RISCV/*.c))
SFF := -O2 -w -DSOFTFLOAT_FAST_INT64 -DLITTLEENDIAN -DSOFTFLOAT_ROUND_ODD -DINLINE_LEVEL=5 -DSOFTFLOAT_FAST_DIV32TO16 -DSOFTFLOAT_FAST_DIV64TO32 -I$(SF)/source/RISCV -I$(SF)/source/include -I$(SF)/include
.PHONY: sim iss sw demo run test random stress fpu xinit linux web page regress clean
sim: $(SF)/softfloat.a            ## the core + reference model in lock step -> build/sim/Vcore
	scripts/build_sim.sh O2
iss: $(SF)/softfloat.a            ## the reference model alone -> build/iss
	scripts/build_iss.sh
$(SF)/softfloat.a: $(SFO)
	ar rcs $@ $^
build/softfloat/%.o: $(SF)/source/%.c
	@mkdir -p $(@D); $(CC) $(SFF) -c $< -o $@
sw:                               ## CoreMark and (if ext/embench exists) Embench
	sw/build_sw.sh
demo:                             ## small programs of the web page -> build/demo
	sw/demo/build.sh
run: sim                          ## make run P=build/demo/pi.elf
	build/sim/Vcore -s $(P)
test: sim                         ## official riscv-tests (scripts/fetch_ext.sh tests first)
	[ -d build/rvtests ] || sw/riscv-tests/build_tests.sh; scripts/run_tests.sh
random: sim                       ## random programs in lock step
	for f in "" "--vm" "--irq" "--vm --irq" "--loop --vm --irq"; do echo "[$$f]"; tests/run_random.sh $${S:-1} $${N:-50} $$f; done
stress: sim
	scripts/stress.sh
fpu:                              ## floating-point units against Berkeley TestFloat (scripts/fetch_ext.sh testfloat first)
	tests/fpu/run.sh
xinit: sim
	scripts/xinit.sh
linux:                            ## scripts/fetch_ext.sh linux first
	sw/linux/build_linux.sh
web:                              ## WebAssembly version (needs Emscripten)
	web/build_web.sh
page: web                         ## the demo page -> build/page, then: python3 -m http.server -d build/page
	web/make_page.sh
regress: sim
	scripts/regress.sh
clean:
	rm -rf build $(SF)/softfloat.a
