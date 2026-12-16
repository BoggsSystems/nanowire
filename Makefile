VERILATOR_FLAGS = --cc --exe --build --assert -Wall -Wno-DECLFILENAME -Irtl -CFLAGS -std=c++17

RTL_SRCS = \
	rtl/nanowire_pkg.sv \
	rtl/lob_top.sv \
	rtl/feature_engine.sv \
	rtl/gbdt_inference.sv \
	rtl/risk_gate.sv \
	rtl/nanowire_top.sv

.PHONY: quant sim rust all clean

quant:
	python3 quant/train_gbdt.py
	python3 quant/shadow_mm.py

sim:
	python3 golden/model.py
	verilator $(VERILATOR_FLAGS) $(RTL_SRCS) sim/tb_nanowire.cpp --top-module nanowire_top
	./obj_dir/Vnanowire_top

rust:
	python3 golden/model.py
	cd engine-rs && cargo build --release --offline
	./engine-rs/target/release/nanowire-engine --all sim/banks.csv sim/vectors.csv

all: quant sim rust

clean:
	rm -rf obj_dir engine-rs/target sim/vectors.csv sim/banks.csv *.vcd
