`timescale 1ns/1ps
// 原寄存器SPM与真实厂商宏逐周期对照；输入在下降沿改变，避免模型时序竞争。
module scratchpad_sram_case #(parameter int WIDTH=8,DEPTH=256)(
    input logic clk,output bit done=0,output int checks=0
);
    import cv32e40x_pkg::*;
    logic rst_n=0;
    logic [BANK_NUM-1:0] wen='0,ren='0;
    logic [$clog2(DEPTH)-1:0] wa[0:BANK_NUM-1],ra[0:BANK_NUM-1];
    logic [WIDTH-1:0] wd[0:BANK_NUM-1],expected[0:BANK_NUM-1],actual[0:BANK_NUM-1];
    scratchpad #(.DATA_WIDTH(WIDTH),.DEPTH_ROWS(DEPTH)) reference_spm(
        clk,rst_n,wen,wa,wd,ren,ra,expected);
    scratchpad_sram_tsmc28 #(.DATA_WIDTH(WIDTH),.DEPTH_ROWS(DEPTH)) macro_spm(
        clk,rst_n,wen,wa,wd,ren,ra,actual);
    task automatic check;
        for(int b=0;b<BANK_NUM;b++)begin
            assert(actual[b]===expected[b])else
                $fatal(1,"SRAM mismatch WIDTH=%0d DEPTH=%0d bank=%0d expected=%h actual=%h",WIDTH,DEPTH,b,expected[b],actual[b]);
            checks++;
        end
    endtask
    initial begin
        foreach(wa[b])begin wa[b]=0;ra[b]=0;wd[b]=0;end
        #1;check();@(negedge clk);rst_n=1;
        for(int a=0;a<DEPTH;a++)begin
            wen='1;ren='1;
            foreach(wa[b])begin wa[b]=$clog2(DEPTH)'(a);ra[b]=wa[b];wd[b]=WIDTH'(a*177+b*379);end
            @(posedge clk);#1;check();@(negedge clk);
        end
        wen='0;ren='1;
        for(int a=0;a<DEPTH;a++)begin
            foreach(ra[b])ra[b]=$clog2(DEPTH)'(a);
            @(posedge clk);#1;check();@(negedge clk);
        end
        for(int t=0;t<1600;t++)begin
            wen=8'($urandom);ren=8'($urandom);
            foreach(wa[b])begin
                wa[b]=$clog2(DEPTH)'($urandom);
                ra[b]=t%3==0 ? wa[b] : $clog2(DEPTH)'($urandom);
                wd[b]=WIDTH'($urandom);
            end
            if(t==400 || t==800)begin #0.2;rst_n=0;#0.2;check();end
            @(posedge clk);#1;check();@(negedge clk);rst_n=1;
        end
        wen=0;ren=0;done=1;
        $display("SRAM CASE PASS width=%0d depth=%0d comparisons=%0d",WIDTH,DEPTH,checks);
    end
endmodule
module scratchpad_sram_tb;
    logic clk=0;always #2.5 clk=~clk;
    wire da,db,dc;
    wire [31:0] ca,cb,cc;
    scratchpad_sram_case #(.WIDTH(8),.DEPTH(256)) a(clk,da,ca);
    scratchpad_sram_case #(.WIDTH(8),.DEPTH(4096)) b(clk,db,cb);
    scratchpad_sram_case #(.WIDTH(32),.DEPTH(256)) c(clk,dc,cc);
    initial begin
        wait(da&&db&&dc);
        $display("SRAM equivalence PASS: %0d bank/geometry comparisons",ca+cb+cc);
        $finish;
    end
    initial begin #1000000;$fatal(1,"SRAM test timeout");end
endmodule
