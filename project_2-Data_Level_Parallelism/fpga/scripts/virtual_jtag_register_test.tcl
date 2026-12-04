# Run with Quartus Programmer Tcl, not the System Console Tcl prompt:
# quartus_stp -t virtual_jtag_register_test.tcl

set hardware_names [get_hardware_names]
if {[llength $hardware_names] == 0} {
    error "No JTAG hardware found. Connect the DE1-SoC USB-Blaster."
}
set hardware_name [lindex $hardware_names 0]

set device_names [get_device_names -hardware_name $hardware_name]
set device_name ""
foreach candidate $device_names {
    if {[string match "*5CSE*" $candidate]} {
        set device_name $candidate
        break
    }
}
if {$device_name eq ""} {
    error "Cyclone V FPGA entry (5CSE) not found on $hardware_name. Devices detected: [join $device_names {, }]"
}

open_device -hardware_name $hardware_name -device_name $device_name
device_lock -timeout 10000

set IR_WRITE 1
set IR_READ_DATA 2
set IR_STATUS 3
set IR_SET_ADDRESS 4
set IR_READ_REQUEST 5
set zero_hex "00000000"
set zero_bits [format "%032b" 0]

proc bits32 {value} {
    return [format "%032b" [expr {$value & 0xFFFFFFFF}]]
}

proc read_mailbox_ready {} {
    global IR_STATUS
    device_virtual_ir_shift -instance_index 0 -ir_value $IR_STATUS -no_captured_ir_value
    set ready_hex [device_virtual_dr_shift \
        -instance_index 0 \
        -length 1 \
        -dr_value 0 \
        -value_in_hex]
    return [expr 0x$ready_hex]
}

proc wait_for_mailbox_ready {phase} {
    for {set attempt 0} {$attempt < 100} {incr attempt} {
        if {[read_mailbox_ready]} {
            return
        }
        after 1
    }
    error "Virtual JTAG mailbox did not acknowledge the $phase operation."
}

proc select_register {address} {
    global IR_SET_ADDRESS
    device_virtual_ir_shift -instance_index 0 -ir_value $IR_SET_ADDRESS -no_captured_ir_value
    device_virtual_dr_shift \
        -instance_index 0 \
        -length 32 \
        -dr_value [bits32 $address] \
        -no_captured_dr_value
}

proc write_register {address value} {
    global IR_WRITE
    wait_for_mailbox_ready "before writing register $address"
    select_register $address
    device_virtual_ir_shift -instance_index 0 -ir_value $IR_WRITE -no_captured_ir_value
    device_virtual_dr_shift \
        -instance_index 0 \
        -length 32 \
        -dr_value [bits32 $value] \
        -no_captured_dr_value
    wait_for_mailbox_ready "write to register $address"
}

proc read_register {address} {
    global IR_READ_REQUEST IR_READ_DATA zero_bits zero_hex
    wait_for_mailbox_ready "before reading register $address"
    select_register $address
    device_virtual_ir_shift -instance_index 0 -ir_value $IR_READ_REQUEST -no_captured_ir_value
    device_virtual_dr_shift \
        -instance_index 0 \
        -length 32 \
        -dr_value $zero_bits \
        -no_captured_dr_value
    wait_for_mailbox_ready "read request for register $address"

    device_virtual_ir_shift -instance_index 0 -ir_value $IR_READ_DATA -no_captured_ir_value
    set value_hex [device_virtual_dr_shift \
        -instance_index 0 \
        -length 32 \
        -dr_value $zero_hex \
        -value_in_hex]
    return [expr 0x$value_hex]
}

proc run_and_check_case {
    case_name expected_hit expected_disc_hi expected_disc_lo
} {
    write_register 7 6
    set cleared_status [read_register 7]
    if {$cleared_status & 0xA} {
        error [format "%s: could not clear done/protocol_error before start (status 0x%08X)." \
            $case_name $cleared_status]
    }

    write_register 7 1

    set completed 0
    for {set attempt 0} {$attempt < 100} {incr attempt} {
        set status [read_register 7]
        if {$status & 8} {
            error [format "%s: FPGA reported protocol error (status 0x%08X)." \
                $case_name $status]
        }
        if {(($status & 2) != 0) && (($status & 1) == 0)} {
            set completed 1
            break
        }
        after 1
    }
    if {!$completed} {
        error "$case_name: ray intersection timed out."
    }

    set actual_hit [expr {($status & 4) != 0}]
    if {$actual_hit != $expected_hit} {
        set discriminant_lo [read_register 8]
        set discriminant_hi [read_register 9]
        set cycles_lo [read_register 10]
        set cycles_hi [read_register 11]
        set batch_hit [read_register 38]
        error [format "%s: expected hit=%d, got status 0x%08X, discriminant=0x%08X%08X, cycles=0x%08X%08X, batch_hit=0x%X." \
            $case_name $expected_hit $status \
            $discriminant_hi $discriminant_lo $cycles_hi $cycles_lo $batch_hit]
    }

    set discriminant_lo [read_register 8]
    set discriminant_hi [read_register 9]
    if {$discriminant_hi != $expected_disc_hi ||
        $discriminant_lo != $expected_disc_lo} {
        error [format "%s: expected discriminant 0x%08X%08X, got 0x%08X%08X." \
            $case_name $expected_disc_hi $expected_disc_lo \
            $discriminant_hi $discriminant_lo]
    }

    set cycles_lo [read_register 10]
    set cycles_hi [read_register 11]
    if {$cycles_lo == 0 && $cycles_hi == 0} {
        error "$case_name: expected a non-zero internal cycle count."
    }

    puts [format "PASS: %s hit=%d discriminant=0x%08X%08X cycles=0x%08X%08X" \
        $case_name $actual_hit $discriminant_hi $discriminant_lo \
        $cycles_hi $cycles_lo]
}

write_register 12 1

set input_registers {
    0 -131072
    1 0
    2 65536
    3 0
    4 0
    5 0
    6 65536
}

foreach {address value} $input_registers {
    write_register $address $value
    set readback [read_register $address]
    set expected [expr {$value & 0xFFFFFFFF}]
    if {$readback != $expected} {
        set status [read_register 7]
        error [format "Register %d mismatch: expected 0x%08X, got 0x%08X; accelerator status=0x%08X (busy=bit0, done=bit1, hit=bit2, protocol_error=bit3)" \
            $address $expected $readback $status]
    }
}

run_and_check_case "forward hit" 1 4 0

write_register 0 -655360000
write_register 2 655360000
run_and_check_case "wide products, non-unit stress" \
    1 0x17D78400 0

write_register 0 131072
write_register 2 65536
run_and_check_case "ray pointing away" 0 4 0

write_register 0 0
run_and_check_case "origin inside circle" 0 4 0

write_register 0 -131072
write_register 1 65536
run_and_check_case "tangent" 1 0 0

write_register 0 -65536
write_register 1 0
run_and_check_case "near root exactly zero" 0 4 0

write_register 0 -131072
write_register 1 131072
run_and_check_case "line misses circle" 0 4294967284 0

write_register 0 -131072
write_register 1 0
write_register 2 0
write_register 3 0
run_and_check_case "zero direction" 0 0 0

# Batch verification (2 rays against 3 circles)
write_register 12 2
write_register 13 -262144
write_register 17 0
write_register 21 65536
write_register 25 0
write_register 14 196608
write_register 18 0
write_register 22 65536
write_register 26 0

write_register 29 -196608
write_register 32 0
write_register 35 47368
write_register 30 0
write_register 33 0
write_register 36 119430
write_register 31 196608
write_register 34 0
write_register 37 27689

write_register 7 6
write_register 7 1

set batch_completed 0
for {set attempt 0} {$attempt < 100} {incr attempt} {
    set status [read_register 7]
    if {$status & 8} {
        error [format "batch test: FPGA reported protocol error (status 0x%08X)." $status]
    }
    if {(($status & 2) != 0) && (($status & 1) == 0)} {
        set batch_completed 1
        break
    }
    after 1
}
if {!$batch_completed} {
    error "batch test: timed out."
}
set batch_hit [read_register 38]
if {$batch_hit != 1} {
    error [format "batch test: expected batch_hit=1, got %d." $batch_hit]
}
set batch_winners [read_register 47]
if {($batch_winners & 0xF) != 0 || (($batch_winners >> 4) & 0xF) != 0xF} {
    error [format "batch test: expected winners 0xF0, got 0x%08X." $batch_winners]
}
if {[read_register 48] <= 0 || [read_register 49] != 0} {
    error "batch test: t_near outputs did not match the hit mask."
}
puts [format "PASS: batch 2-ray x 3-circle test batch_hit=0x%X" $batch_hit]
set batch_cycles_lo [read_register 10]
set batch_cycles_hi [read_register 11]
if {$batch_cycles_lo == 0 && $batch_cycles_hi == 0} {
    error "batch test: expected a non-zero internal cycle count."
}
puts [format "PASS: batch internal cycles=0x%08X%08X" \
    $batch_cycles_hi $batch_cycles_lo]

# Invalid batch sizes must be rejected instead of silently clamped.
write_register 12 0
set status [read_register 7]
if {($status & 8) == 0} {
    error "batch size 0 was not rejected with protocol_error."
}
puts "PASS: batch size 0 rejected"
write_register 7 4
if {[read_register 7] & 8} {
    error "protocol_error did not clear through REG_CONTROL[2]."
}

write_register 12 5
set status [read_register 7]
if {($status & 8) == 0} {
    error "batch size 5 was not rejected with protocol_error."
}
puts "PASS: batch size 5 rejected"
write_register 7 4

# An out-of-range register read must report a protocol error.
read_register 57
set status [read_register 7]
if {($status & 8) == 0} {
    error "out-of-range register read was not rejected with protocol_error."
}
puts "PASS: out-of-range register read rejected"

# Load and read back a four-object scene using the indexed descriptor port.
write_register 7 4
write_register 52 4
if {[read_register 52] != 4} {
    error "Scene count register did not accept four objects."
}
set four_object_scene {
    53 0 54 1310720 55 1310720 56 0
    53 1 54 1966080 55 1966080 56 0
    53 2 54 2621440 55 2621440 56 0
    53 3 54 0 55 131072 56 16384
}
foreach {address value} $four_object_scene {
    write_register $address $value
}
write_register 53 3
if {[read_register 54] != 0 || [read_register 55] != 131072 ||
    [read_register 56] != 16384} {
    error "Indexed fourth-object descriptor readback failed."
}
puts "PASS: indexed four-object scene load/readback"

# Invalid object counts and indices must preserve the previous scene.
write_register 7 4
write_register 52 5
set status [read_register 7]
if {($status & 8) == 0 || [read_register 52] != 4} {
    error "Scene count 5 was not rejected atomically."
}
write_register 7 4
write_register 53 4
set status [read_register 7]
if {($status & 8) == 0 || [read_register 53] != 3} {
    error "Scene index 4 was not rejected atomically."
}
puts "PASS: invalid scene count and index rejected"

# Verify that the fourth descriptor can win an actual intersection.
write_register 7 4
write_register 53 0
write_register 54 1310720
write_register 55 1310720
write_register 56 0
write_register 53 1
write_register 54 1966080
write_register 55 1966080
write_register 56 0
write_register 53 2
write_register 54 2621440
write_register 55 2621440
write_register 56 0
write_register 53 3
write_register 54 0
write_register 55 131072
write_register 56 16384
write_register 13 0
write_register 17 0
write_register 21 0
write_register 25 65536
write_register 12 1
write_register 7 6
write_register 7 1
set fourth_object_completed 0
for {set attempt 0} {$attempt < 100} {incr attempt} {
    set status [read_register 7]
    if {$status & 8} {
        error "Fourth-object direct batch reported protocol_error."
    }
    if {(($status & 2) != 0) && (($status & 1) == 0)} {
        set fourth_object_completed 1
        break
    }
    after 1
}
if {!$fourth_object_completed ||
    ([read_register 38] & 1) != 1 ||
    ([read_register 47] & 0xF) != 3 ||
    [read_register 48] != 98304} {
    error "Fourth-object hit did not return index 3 and t_near=98304."
}
puts "PASS: fourth object selected as winner (index 3)"

# Configure and execute a deterministic four-ray batch through the register map.
write_register 7 6
write_register 4 0
write_register 5 0
write_register 6 65536

set direct_batch_inputs {
    13 -131072
    14 131072
    15 -131072
    16 -131072
    17 0
    18 0
    19 0
    20 65536
    21 65536
    22 65536
    23 0
    24 65536
    25 0
    26 0
    27 0
    28 0
}
foreach {address value} $direct_batch_inputs {
    write_register $address $value
}

write_register 12 4
if {[read_register 12] != 4} {
    error "Direct batch-size register did not accept batch_size=4."
}
puts "PASS: direct batch-size register configured four rays"

write_register 7 6
write_register 7 1

set direct_batch_completed 0
for {set attempt 0} {$attempt < 100} {incr attempt} {
    set status [read_register 7]
    if {$status & 8} {
        error [format "Direct-register batch: FPGA reported protocol error (status 0x%08X)." $status]
    }
    if {(($status & 2) != 0) && (($status & 1) == 0)} {
        set direct_batch_completed 1
        break
    }
    after 1
}
if {!$direct_batch_completed} {
    error "Direct-register batch: timed out."
}
if {$status != 6} {
    error [format "Direct-register batch: expected status 0x00000006, got 0x%08X." $status]
}

set direct_batch_expected {
    38 9
    39 0
    40 0
    41 0
    42 0
    43 4
    44 4
    45 0
    46 0
    47 0x0FF0
    48 65536
    49 0
    50 0
    51 131072
}
foreach {address expected} $direct_batch_expected {
    set actual [read_register $address]
    if {$actual != $expected} {
        error [format "Direct-register batch register %d mismatch: expected 0x%08X, got 0x%08X." \
            $address $expected $actual]
    }
}
puts "PASS: direct-register four-ray exact outputs"
set direct_batch_cycles_lo [read_register 10]
set direct_batch_cycles_hi [read_register 11]
if {$direct_batch_cycles_lo == 0 && $direct_batch_cycles_hi == 0} {
    error "Direct-register four-ray batch: expected a non-zero internal cycle count."
}
puts [format "PASS: direct-register four-ray internal cycles=0x%08X%08X" \
    $direct_batch_cycles_hi $direct_batch_cycles_lo]

# Invalid direct batch sizes must preserve the last valid size.
write_register 7 4
write_register 12 0
set status [read_register 7]
if {($status & 8) == 0 || [read_register 12] != 4} {
    error "Batch size 0 was not rejected while preserving batch_size=4."
}
puts "PASS: direct batch size 0 rejected"

write_register 7 4
write_register 12 5
set status [read_register 7]
if {($status & 8) == 0 || [read_register 12] != 4} {
    error "Batch size 5 was not rejected while preserving batch_size=4."
}
puts "PASS: direct batch size 5 rejected"

device_unlock
close_device

puts "PASS: all JTAG ray-circle cases"
