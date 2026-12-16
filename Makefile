VERILATOR_FLAGS = --cc --exe --build --assert -Wall -Wno-DECLFILENAME -Irtl -CFLAGS -std=c++17

RTL_SRCS = \
	rtl/nanowire_pkg.sv \
	rtl/lob_top.sv \
	rtl/feature_engine.sv \
	rtl/gbdt_inference.sv \
	rtl/risk_gate.sv \
	rtl/nanowire_top.sv

.PHONY: sim clean

sim:
	python3 golden/model.py
	verilator $(VERILATOR_FLAGS) $(RTL_SRCS) sim/tb_nanowire.cpp --top-module nanowire_top
	./obj_dir/Vnanowire_top

clean:
	rm -rf obj_dir sim/vectors.csv sim/banks.csv *.vcd
