# Nanowire 1U Appliance — AMD Vivado Synthesis, Place & Route, and Timing Closure
# Target: AWS EC2 F2 Virtex UltraScale+ VU47P (xcvu47p-fsvh2892-2-e) @ 322.265 MHz

file mkdir reports

# Select exact VU47P part, falling back cleanly if speedgrade/package string differs
set part "xcvu47p-fsvh2892-2-e"
if {[llength [get_parts -quiet $part]] == 0} {
    set candidates [get_parts -quiet xcvu47p*]
    if {[llength $candidates] > 0} {
        set part [lindex $candidates 0]
    } else {
        set candidates [get_parts -quiet xcvu*]
        if {[llength $candidates] > 0} {
            set part [lindex $candidates 0]
        } else {
            error "No Virtex UltraScale+ (xcvu*) parts found in this Vivado installation."
        }
    }
}
puts "NANOWIRE_TARGET_PART=$part"

# Read SystemVerilog RTL in dependency order
set rtl_files [list \
    rtl/nanowire_pkg.sv \
    rtl/gbdt_inference.sv \
    rtl/risk_gate.sv \
    rtl/symbol_lut.sv \
    rtl/axi_lite_csr.sv \
    rtl/wire_parser.sv \
    rtl/cancel_emitter.sv \
    rtl/nanowire_bram_core.sv \
    rtl/nanowire_appliance_top.sv \
]

foreach f $rtl_files {
    puts "Reading $f ..."
    read_verilog -sv $f
}

# Write inline XDC constraints (322.265625 MHz 25G/100G MAC clock + 125 MHz AXI-Lite clock)
set xdc_fh [open "nanowire_ooc.xdc" w]
puts $xdc_fh "create_clock -name clk -period 3.103 \[get_ports clk\]"
puts $xdc_fh "create_clock -name s_axi_aclk -period 8.000 \[get_ports s_axi_aclk\]"
puts $xdc_fh "set_clock_groups -asynchronous -group \[get_clocks clk\] -group \[get_clocks s_axi_aclk\]"
close $xdc_fh

# Out-of-context synthesis (no IOBUF limit on raw module ports)
synth_design -top nanowire_appliance_top -part $part -mode out_of_context -flatten_hierarchy rebuilt

read_xdc nanowire_ooc.xdc

# Physical implementation & timing closure
opt_design
place_design
phys_opt_design
route_design

# Generate official AMD Vivado reports
report_utilization -file reports/utilization.rpt
report_utilization -hierarchical -hierarchical_depth 2 -file reports/utilization_hier.rpt
report_timing_summary -delay_type min_max -report_unconstrained -check_timing_verbose -max_paths 5 -file reports/timing_summary.rpt
report_power -file reports/power.rpt

puts "VIVADO_BUILD_COMPLETE PART=$part"
