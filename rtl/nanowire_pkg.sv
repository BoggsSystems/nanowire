package nanowire_pkg;

    typedef enum logic [1:0] {
        ACT_NONE         = 2'd0,
        ACT_QUOTE        = 2'd1,
        ACT_CANCEL_TOXIC = 2'd2,
        ACT_FIRE_IOC     = 2'd3
    } action_e;

    function automatic logic signed [15:0] clamp_s16(input logic signed [31:0] val);
        if (val > 32'sd32767)       return 16'sd32767;
        else if (val < -32'sd32768) return -16'sd32768;
        else                        return val[15:0];
    endfunction

    function automatic logic signed [31:0] abs_s32(input logic signed [31:0] val);
        return (val < 32'sd0) ? -val : val;
    endfunction

    typedef struct packed {
        logic [2:0]        root_feat;
        logic signed [15:0] root_thresh;
        logic [2:0]        left_feat;
        logic signed [15:0] left_thresh;
        logic [2:0]        right_feat;
        logic signed [15:0] right_thresh;
        logic signed [15:0] leaf0;
        logic signed [15:0] leaf1;
        logic signed [15:0] leaf2;
        logic signed [15:0] leaf3;
    } gbdt_tree_t;

endpackage
