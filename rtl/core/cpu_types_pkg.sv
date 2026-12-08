package cpu_types_pkg;
  typedef enum logic [3:0] {
    KindAlu=0, KindBranch=1, KindJal=2, KindJalr=3, KindLoad=4,
    KindStore=5, KindM=6, KindCsr=7, KindSystem=8,
    KindAmo=9 // A extension (LR/SC/AMO.W); only decoded when cpu AtomicA=1
  } instruction_kind_e;
  // Stable 3-bit decoder/WB contract. Keep explicit encodings and field width.
  localparam logic [2:0] SysEcall = 3'd0;
  localparam logic [2:0] SysEbreak = 3'd1;
  localparam logic [2:0] SysMret = 3'd2;
  localparam logic [2:0] SysFence = 3'd3;
  localparam logic [2:0] SysFenceI = 3'd4;
  localparam logic [2:0] SysWfi = 3'd5;
  localparam logic [2:0] SysSret = 3'd6;   // PrivS only
  localparam logic [2:0] SysSfence = 3'd7; // PrivS only (SFENCE.VMA)

  typedef struct packed {
    logic illegal;
    logic [31:0] illegal_tval;
    instruction_kind_e kind;
    logic [4:0] rs1, rs2, rd;
    logic use_rs1, use_rs2, write_rd;
    logic a_pc, b_imm;
    logic [31:0] immediate;
    logic [3:0] alu_op;
    logic [2:0] function3;
    logic [11:0] csr_addr;
    logic [2:0] system_op; // Sys*: serialized effects become architectural at WB.
  } decoded_t;
  typedef struct packed {
    logic valid;
    logic [63:0] order;
    logic [31:0] pc,insn;
    logic [4:0] rd;
    logic [31:0] value,next_pc,mem_addr,mem_rdata,mem_wdata;
    logic [3:0] mem_rmask,mem_wmask;
  } retirement_t;

    // Exact legacy CPU slot layout; shared only to expose typed unit boundaries.
    typedef struct packed {
        logic valid,done,started,fault;
        logic [2:0] owner;
        logic a_ready,b_ready;
        logic [2:0] a_owner,b_owner;
        logic [31:0] pc,insn,a,b,result,next_pc,predicted_next,address,raw_read;
        logic [4:0] cause;
        logic [31:0] tval;
        decoded_t dec;
    } pipeline_slot_t;
endpackage
