module bench_io (
    input logic clk_i, rst_i, running_i, hdmi_mode_i, release_uart_i, failed_i, snapshot_busy_i,
    input cpu_types_pkg::retirement_t retire_i [2],
    input logic valid_i, write_i,
    output logic ready_o,
    input logic [31:0] address_i, data_i,
    input logic [3:0] mask_i,
    input logic [2:0] owner_i,
    output logic valid_o,
    input logic ready_i,
    output logic [31:0] data_o,
    output logic error_o,
    output logic [2:0] owner_o,
    output logic committed_o, fault_o, crc_ok_o, formal_o,
    output logic measured_o,
    output logic [31:0] cycles_o, instructions_o,
    input logic uart_ready_i,
    output logic uart_valid_o,
    output logic [7:0] uart_data_o,
    input logic pixel_clk_i,
    input logic [10:0] page_address_i,
    output logic [7:0] page_data_o
);
    logic [7:0] report_mem [0:2047];
    logic [7:0] page_mem [0:2047];
    logic [11:0] report_length_q, report_read_q;
    logic active_q, begin_seen_q, window_done_q, report_wait_q;
    logic [31:0] cycles_q, instructions_q, single_q, dual_q, branch_q, load_q;
    logic [31:0] software_ticks_q, crc0_q, crc1_q, iterations_q, flags_q;
    logic [1:0] retire_count;
    logic [32:0] instruction_sum;
    logic [7:0] report_byte_q;
    logic [4:0] error_read_q;
    localparam logic [191:0] ErrorText = "\nT068_ERROR invalid_run\n";
    wire error_phase = failed_i && report_read_q >= report_length_q;
    assign uart_data_o = error_phase ? ErrorText[(23-error_read_q)*8 +: 8] : report_byte_q;
    assign instruction_sum = {1'b0, instructions_q} + retire_count;
    logic mcycle_read;
    wire accept = valid_i && ready_o;
    wire console = address_i == 32'h80007fe0 && mask_i == 4'b0001;
    wire page = address_i[31:11] == (32'h40001000 >> 11);
    assign ready_o = (!valid_o || ready_i) && !(page && snapshot_busy_i);
    assign measured_o = active_q;
    assign cycles_o = cycles_q;
    assign instructions_o = instructions_q;
    assign uart_valid_o = release_uart_i && !report_wait_q && (report_read_q < report_length_q || (failed_i && error_read_q < 24));
    assign crc_ok_o = crc0_q == 32'he714e9f5 && crc1_q == 32'h8e3a1fd7;
    assign formal_o = crc_ok_o && window_done_q && software_ticks_q == cycles_q &&
        cycles_q >= 1000000000 && iterations_q != 0 && flags_q == 3 && !fault_o && !failed_i;
    always_comb begin
        retire_count = {1'b0, retire_i[0].valid} + {1'b0, retire_i[1].valid};
        mcycle_read = 0;
        for (integer k = 0; k < 2; k = k + 1)
            if (retire_i[k].valid && retire_i[k].insn[6:0] == 7'h73 &&
                retire_i[k].insn[31:20] == 12'hb00 && retire_i[k].insn[14:12] != 0)
                mcycle_read = 1;
    end
    // True independent, synchronous page port. Producer holds the whole page
    // immutable before valid crosses domains; it is never CPU RAM/LSU traffic.
    always_ff @(posedge pixel_clk_i) page_data_o <= page_mem[page_address_i];
    always_ff @(posedge clk_i) report_byte_q <= report_mem[report_read_q[10:0]];
    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            valid_o <= 0;
            data_o <= 0;
            error_o <= 0;
            owner_o <= 0;
            report_length_q <= 0;
            report_read_q <= 0;
            report_wait_q <= 0;
            error_read_q <= 0;
            active_q <= 0;
            begin_seen_q <= 0;
            window_done_q <= 0;
            cycles_q <= 0;
            instructions_q <= 0;
            single_q <= 0;
            dual_q <= 0;
            branch_q <= 0;
            load_q <= 0;
            software_ticks_q <= 0;
            crc0_q <= 0;
            crc1_q <= 0;
            iterations_q <= 0;
            flags_q <= 0;
            committed_o <= 0;
            fault_o <= 0;
        end else begin
            if (valid_o && ready_i) valid_o <= 0;
            report_wait_q <= 0;
            if (uart_valid_o && uart_ready_i) begin
                if (error_phase) error_read_q <= error_read_q + 1'b1;
                else report_read_q <= report_read_q + 1'b1;
                report_wait_q <= 1;
            end
            if (!running_i) active_q <= 0;
            if (running_i && mcycle_read) begin
                if (!begin_seen_q) begin
                    begin_seen_q <= 1;
                    active_q <= 1;
                end else if (active_q) begin
                    active_q <= 0;
                    window_done_q <= 1;
                end else fault_o <= 1;
            end
            if (active_q) begin
                cycles_q <= cycles_q + 1'b1;
                instructions_q <= instruction_sum[31:0];
                if (&cycles_q || instruction_sum[32]) fault_o <= 1;
                if (retire_count == 1) single_q <= single_q + 1'b1;
                if (retire_count == 2) dual_q <= dual_q + 1'b1;
                for (integer k = 0; k < 2; k = k + 1) begin
                    if (retire_i[k].valid && retire_i[k].insn[6:0] == 7'h63) branch_q <= branch_q + 1'b1;
                    if (retire_i[k].valid && retire_i[k].insn[6:0] == 7'h03) load_q <= load_q + 1'b1;
                end
            end
            if (accept) begin
                valid_o <= 1;
                owner_o <= owner_i;
                data_o <= 0;
                error_o <= 0;
                if (write_i) begin
                    if (committed_o || active_q) fault_o <= 1;
                    else if (console) begin
                        if (report_length_q == 2048) fault_o <= 1;
                        else begin
                            report_mem[report_length_q[10:0]] <= data_i[7:0];
                            report_length_q <= report_length_q + 1'b1;
                        end
                    end else if (page) begin
                        if (mask_i == (4'b1 << address_i[1:0]))
                            page_mem[address_i[10:0]] <= data_i >> (8 * address_i[1:0]);
                        else error_o <= 1;
                    end else if (mask_i == 4'hf && address_i[1:0] == 0 && address_i[31:8] == 24'h400000) case (address_i[7:0])
                        8'h18: if (data_i == 32'hc0680001 && window_done_q && software_ticks_q == cycles_q && iterations_q != 0 && flags_q[0] && flags_q[1] == (cycles_q >= 32'd1000000000) && flags_q[31:2] == 0 && crc_ok_o && !fault_o) committed_o <= 1;
                            else fault_o <= 1;
                        8'h24: software_ticks_q <= data_i;
                        8'h28: crc0_q <= data_i;
                        8'h2c: crc1_q <= data_i;
                        8'h30: iterations_q <= data_i;
                        8'h34: flags_q <= data_i;
                        default: error_o <= 1;
                    endcase
                    else error_o <= 1;
                end else if (address_i[31:8] == 24'h400000) case (address_i[7:0])
                    8'h00: data_o <= cycles_q;
                    8'h04: data_o <= instructions_q;
                    8'h08: data_o <= single_q;
                    8'h0c: data_o <= dual_q;
                    8'h10: data_o <= branch_q;
                    8'h14: data_o <= load_q;
                    8'h1c: data_o <= {31'b0, hdmi_mode_i};
                    8'h20: data_o <= {29'b0, fault_o, window_done_q, active_q};
                    default: error_o <= 1;
                endcase
                else error_o <= 1;
            end
        end
    end
endmodule
