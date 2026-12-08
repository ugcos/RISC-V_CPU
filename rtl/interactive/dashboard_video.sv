module dashboard_video (
    input logic clk_i, rst_i, enable_i, crc_ok_i, formal_i, failed_i,
    output logic [10:0] page_address_o,
    input logic [7:0] page_data_i,
    output logic hs_o, vs_o, de_o,
    output logic [23:0] rgb_o
);
    `include "font5x7.svh"
    logic [10:0] h_q;
    logic [9:0] v_q;
    logic [10:0] x;
    logic [9:0] y;
    logic hs_q, vs_q, de_q, area_q, accent_q, panel_q;
    logic [2:0] glyph_x_q, glyph_y_q;
    logic [4:0] glyph;
    logic [5:0] character_q;
    logic [7:0] character;
    logic ink;
    wire active = h_q >= 370 && h_q < 1650 && v_q >= 30 && v_q < 750;
    always_comb begin
        x = active ? h_q - 370 : 0;
        y = active ? v_q - 30 : 0;
        // 64 x 32 cells at x128/y96. The score row is doubled to 32px.
        page_address_o = ((((y - 96) >> 4) & 31) << 6) | (((x - 128) >> 4) & 63);
        if (y >= 192 && y < 224) page_address_o = (6 * 64) + ((x - 128) >> 5);
        character = page_data_i;
        if (failed_i) case (character_q)
            0: character = "E";
            1, 2, 4: character = "R";
            3: character = "O";
            default: character = " ";
        endcase
        glyph = font_row(character >= "a" && character <= "z" ? character - 32 : character, glyph_y_q);
        ink = area_q && glyph_x_q < 5 && glyph[3'd4 - glyph_x_q];
    end
    always_ff @(posedge clk_i) begin
        if (rst_i || !enable_i) begin
            h_q <= 0;
            v_q <= 0;
            hs_q <= 0;
            vs_q <= 0;
            de_q <= 0;
            area_q <= 0;
            accent_q <= 0;
            panel_q <= 0;
            glyph_x_q <= 0;
            character_q <= 0;
            glyph_y_q <= 0;
            hs_o <= 0;
            vs_o <= 0;
            de_o <= 0;
            rgb_o <= 0;
        end else begin
            if (h_q == 1649) begin
                h_q <= 0;
                if (v_q == 749) v_q <= 0;
                else v_q <= v_q + 1'b1;
            end else h_q <= h_q + 1'b1;
            hs_q <= h_q >= 110 && h_q < 150;
            vs_q <= v_q >= 5 && v_q < 10;
            de_q <= active;
            area_q <= active && x >= 128 && x < 1152 && y >= 96 && y < 608;
            glyph_x_q <= x[3:1];
            character_q <= page_address_o[5:0];
            glyph_y_q <= y[3:1];
            if (y >= 192 && y < 224) begin
                glyph_x_q <= x[4:2];
                glyph_y_q <= y[4:2];
            end
            accent_q <= y < 240;
            panel_q <= x >= 96 && x < 1184 && y >= 80 && y < 640;
            hs_o <= hs_q;
            vs_o <= vs_q;
            de_o <= de_q;
            if (!de_q) rgb_o <= 0;
            else if (ink) rgb_o <= failed_i ? 24'hff7070 : accent_q ? 24'h38dbef : 24'hd9e8f5;
            else if (panel_q) rgb_o <= 24'h13283c;
            else rgb_o <= 24'h081421;
            // Discrete validity indicator is based on frozen hardware flags,
            // never on a hardcoded benchmark answer or a live CPU load.
            if (de_q && !area_q && panel_q && formal_i && crc_ok_i) rgb_o <= 24'h163c39;
        end
    end
endmodule
