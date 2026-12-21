VERILATOR_FLAGS = --cc --exe --build --assert -Wall -Wno-DECLFILENAME -Irtl -CFLAGS -std=c++17

RTL_SRCS = \
	rtl/nanowire_pkg.sv \
	rtl/lob_top.sv \
	rtl/feature_engine.sv \
	rtl/gbdt_inference.sv \
	rtl/risk_gate.sv \
	rtl/nanowire_top.sv

APPLIANCE_SRCS = \
	rtl/nanowire_pkg.sv \
	rtl/gbdt_inference_v2.sv \
	rtl/axi_lite_csr.sv \
	rtl/wire_parser.sv \
	rtl/cancel_emitter.sv \
	rtl/symbol_lut.sv \
	rtl/nanowire_bram_core.sv \
	rtl/nanowire_appliance_top.sv

.PHONY: quant sim tracker appliance parsers fuzz cosim rust control-test all clean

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

appliance:
	verilator $(VERILATOR_FLAGS) --Mdir obj_dir_appliance $(APPLIANCE_SRCS) sim/tb_appliance.cpp --top-module nanowire_appliance_top
	./obj_dir_appliance/Vnanowire_appliance_top

cosim: appliance
	python3 control-plane/test_cosim.py

parsers:
	verilator $(VERILATOR_FLAGS) --Mdir obj_dir_parsers rtl/parser_sbe.sv rtl/parser_ouch50.sv rtl/parsers_tb_top.sv sim/tb_parsers.cpp --top-module parsers_tb_top
	./obj_dir_parsers/Vparsers_tb_top

fuzz:
	PATH="/usr/bin:$$PATH" verilator $(VERILATOR_FLAGS) --Mdir obj_dir_fuzz $(APPLIANCE_SRCS) sim/tb_rtl_fuzz.cpp --top-module nanowire_appliance_top
	./obj_dir_fuzz/Vnanowire_appliance_top
	PATH="/usr/bin:$$PATH" verilator $(VERILATOR_FLAGS) --Mdir obj_dir_parsers_fuzz rtl/parser_sbe.sv rtl/parser_ouch50.sv rtl/parsers_tb_top.sv sim/tb_parsers_fuzz.cpp --top-module parsers_tb_top
	./obj_dir_parsers_fuzz/Vparsers_tb_top

all: quant sim appliance parsers cosim rust control-test

clean:
	rm -rf obj_dir obj_dir_tracker obj_dir_appliance obj_dir_parsers obj_dir_fuzz obj_dir_parsers_fuzz engine-rs/target sim/vectors.csv sim/banks.csv *.vcd
