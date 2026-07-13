# prog.tcl — program a bitfile to the first JTAG target via Vivado hw_manager.
# Usage: vivado -mode batch -source scripts/prog.tcl -tclargs path/to/file.bit [device_index]

set bitfile [lindex $argv 0]
set idx     0
if { $argc > 1 } { set idx [lindex $argv 1] }

if { $bitfile eq "" || ![file exists $bitfile] } {
    puts "ERROR: bitfile not found: '$bitfile'"
    exit 1
}

open_hw_manager
connect_hw_server -quiet
open_hw_target
set dev [lindex [get_hw_devices] $idx]
current_hw_device $dev
refresh_hw_device $dev
set_property PROGRAM.FILE $bitfile $dev
program_hw_devices $dev
close_hw_manager
puts "== Programmed $bitfile to device index $idx =="
