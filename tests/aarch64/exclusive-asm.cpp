// CPU unit test for the device template parser and encoder. Write the emitted
// words and an independent assembler input for a byte-for-byte comparison.
#include <cassert>
#include <cstdio>
#include <cstring>
#include <string>
#include "common.cuh"
#include "gpu_a64_exclusive.cuh"

struct Recorder {
    void a64_system(unsigned word) { assert(fwrite(&word,4,1,stdout)==1); }
};

static bool assemble(const std::string& text, unsigned outputs, const char* input,
                     bool memory, bool cas=false, bool emit=true, const char* mem="+Q") {
    A64ExclusiveAsm loop{};
    loop.text=text.data();
    loop.len=text.size();
    loop.outputs=outputs;
    loop.inputs=cas ? 2 : 1;
    loop.memory=memory;
    const char* names[]={"tmp","seen","cell","old","next"};
    for (unsigned i=0; i<outputs+loop.inputs; ++i) {
        auto& arg=loop.args[i];
        arg.name=names[i];
        arg.len=strlen(names[i]);
        const char* c=i<outputs-1 ? "=&r" : i==outputs-1 ? mem : i==outputs ? input : "r";
        arg.size=strlen(c);
        assert(arg.size<sizeof(arg.constraint));
        strcpy(arg.constraint,c);
    }
    if (!loop.parse()) return false;
    Recorder recorder;
    if (emit) loop.assemble(recorder);
    return true;
}

int main(int argc, char** argv) {
    assert(argc==2);
    FILE* reference=fopen(argv[1],"w");
    assert(reference);
    const char* ops[]={"add","sub","and","orr","eor","bic"};
    for (bool wide : {false,true}) for (auto op : ops) {
        std::string r=wide ? "x" : "w", v=wide ? "%" : "%w";
        const char* constraint=!strcmp(op,"add") ? "Ir" : !strcmp(op,"sub") ? "Jr" :
                               !strcmp(op,"bic") ? "r" : wide ? "Lr" : "Kr";
        std::string text="// update\n\tprfm\tpstl1strm, %3\n1: ldaxr "+v+"0, %3\n"+
            op+" "+v+"1, "+v+"0, "+v+"4\nstlxr %w2, "+v+"1, %3\ncbnz %w2, 1b\ndmb ish";
        assert(assemble(text,4,constraint,true));
        std::string expected="prfm pstl1strm,[x3]\n1: ldaxr "+r+"10,[x3]\n"+
            op+" "+r+"9,"+r+"10,"+r+"8\nstlxr w11,"+r+"9,[x3]\ncbnz w11,1b\ndmb ish\nmov x8,x9\n";
        fputs(expected.c_str(),reference);
    }
    for (int size : {1,2,4,8}) for (bool fence : {false,true}) {
        std::string r=size==8 ? "x" : "w", v="%"+r, s=size==1 ? "b" : size==2 ? "h" : "";
        std::string end=fence ? "dmb ish\n" : "";
        std::string text="1: ldxr"+s+" "+v+"[seen], %[cell]\neor "+v+"[tmp], "+v+"[seen], "+v+
            "[old]\ncbnz "+v+"[tmp], 2f\nstlxr"+s+" %w[tmp], "+v+"[next], %[cell]\ncbnz %w[tmp], 1b\n"+end+"2:";
        assert(assemble(text,3,size==8 ? "Lr" : "Kr",true,true));
        std::string expected="1: ldxr"+s+" "+r+"9,[x3]\neor "+r+"11,"+r+"9,"+r+"10\ncbnz "+
            r+"11,2f\nstlxr"+s+" w11,"+r+"8,[x3]\ncbnz w11,1b\n"+end+"2: mov x8,x9\n";
        fputs(expected.c_str(),reference);
        text.replace(text.find("[old]"),5,"[next]");
        assert(!assemble(text,3,"r",true,true,false));
    }
    std::string loop="1: ldxr %w0, %2\nadd %w0, %w0, %w3\nstxr %w1, %w0, %2\ncbnz %w1, 1b";
    assert(assemble(loop,3,"r",false));
    fputs("1: ldxr w10,[x3]\nadd w9,w10,w8\nstxr w11,w9,[x3]\ncbnz w11,1b\nmov x8,x9\n",reference);
    for (unsigned n=0; n<loop.size(); ++n)
        assert(!assemble(loop.substr(0,n),3,"r",false,false,false));
    for (auto extra : {"\ndmb","\ndmb ish","\nnop",";ret","0","\n2:"})
        assert(!assemble(loop+extra,3,"r",false,false,false));
    assert(!assemble(loop,3,"r",false,false,false,"=Q"));
    assert(!assemble(loop,3,"Jr",false,false,false));
    assert(!assemble(loop,4,"Ir",false,false,false));
    assert(fclose(reference)==0);
}
