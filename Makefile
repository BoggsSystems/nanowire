VERILATOR_FLAGS = --cc --exe --build --assert -Wall -Wno-DECLFILENAME -Irtl -CFLAGS -std=c++17

RTL_SRCS = \
	rtl/nanowire_pkg.sv \
	rtl/lob_top.sv \
	rtl/feature_engine.sv \
	rtl/gbdt_inference.sv \
	rtl/risk_gate.sv \
	rtl/nanowire_top.sv

.PHONY: quant sim tracker rust control-test all clean

quant:
	python3 quant/train_gbdt.py
	python3 quant/shadow_mm.py

tracker:
	verilator $(VERILATOR_FLAGS) --Mdir obj_dir_tracker rtl/nanowire_pkg.sv rtl/order_tracker.sv sim/tb_order_tracker.cpp --top-module order_tracker
	./obj_dir_tracker/Vorder_tracker

sim: tracker
	python3 golden/model.py
	verilator $(VERILATOR_FLAGS) $(RTL_SRCS) sim/tb_nanowire.cpp --top-module nanowire_top
	./obj_dir/Vnanowire_top

rust:
	python3 golden/model.py
	cd engine-rs && cargo build --release --offline
	./engine-rs/target/release/nanowire-engine --all sim/banks.csv sim/vectors.csv

control-test:
	python3 control-plane/test_control_plane.py

all: quant sim rust control-test

clean:
	rm -rf obj_dir obj_dir_tracker engine-rs/target sim/vectors.csv sim/banks.csv *.vcd
