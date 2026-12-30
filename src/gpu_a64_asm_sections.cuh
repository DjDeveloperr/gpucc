#pragma once
// Named section streams have independent locations and subsection tails.
// Reserve storage in the device plan, never on the kernel's call stack.
struct Sections {
    static constexpr unsigned words=16384, limit=8, streams=4;
    enum Kind { Code, Alternatives, Exceptions, Strings };
    struct Item {
        char name[133]; // includes the .rela prefix
        unsigned flags,alignment,slot,kind,size,secondary,mapping;
        unsigned index,symbol,offset,nrel,reloff,name_id,rel_id;
        bool referenced;
    } items[limit];
    unsigned count, slots, depth, stack[4], partial, pool;
    unsigned contents[streams][words];
    struct Event { unsigned at,id,type,offset; } events[96];
    unsigned nevent;
    enum { Section, Data, Instruction, Pending };
    __device__ unsigned* buffer(unsigned i) { return contents[items[i].slot]; }
    __device__ bool event(unsigned at, unsigned id, unsigned type, unsigned offset=0) {
        if (nevent==sizeof(events)/sizeof(events[0])) return false;
        events[nevent++]={at,id,type,offset};
        return true;
    }
    __device__ bool map(unsigned id, unsigned at, unsigned offset, bool data) {
        unsigned type=data ? Data : Instruction;
        if (items[id].mapping==type) return true;
        items[id].mapping=type;
        return event(at,id,type,offset);
    }
    __device__ unsigned find(Token name) const {
        for (unsigned i=0; i<count; ++i) if (name.is(items[i].name+5)) return i;
        return count;
    }
    __device__ bool add(Token name, unsigned flags, unsigned at, unsigned kind=Code) {
        if (count==limit || !name.n || name.n>=sizeof(items[0].name)-5 || find(name)!=count ||
            (kind==Code && slots==streams)) return false;
        auto& next=items[count];
        next.flags=flags;
        next.kind=kind;
        if (kind==Code) next.slot=slots++;
        next.alignment=flags==6 ? 4 : 1;
        for (unsigned i=0; i<5; ++i) next.name[i]=".rela"[i];
        for (unsigned i=0; i<name.n; ++i) next.name[i+5]=name.s[i];
        // A reference to a section base in an earlier .set reserves
        // its symbol position before the first switch into that section.
        bool forward=false;
        for (unsigned i=0; i<nevent; ++i) {
            auto& e=events[i];
            if (e.type!=Pending || !name.is(aliases[e.id].section)) continue;
            e.id=count;
            e.type=Section;
            forward=true;
            break;
        }
        if (!forward && !event(at,count,Section)) return false;
        ++count;
        return kind==Code || map(count-1,at,0,true);
    }
    __device__ bool alternative(unsigned at) {
        return add({".altinstructions",16},2,at,Alternatives);
    }
    __device__ bool exception(unsigned at, bool bug, bool kvm) {
        Token name=bug ? Token{"__bug_table",11} :
                   kvm ? Token{"__kvm_ex_table",14} : Token{"__ex_table",10};
        return add(name,bug ? 3 : 2,at,Exceptions) &&
               (!bug || add({".rodata.str",11},0x32,at,Strings));
    }
    struct Alias { unsigned name,target; uint64_t base; char section[128]; } aliases[16];
    unsigned nalias;
    __device__ bool deferred(unsigned index) const {
        for (unsigned i=0; i<nalias; ++i) if (aliases[i].name==index) return true;
        return false;
    }
    // A local difference can involve a forward label. A reference to an
    // external minus a local label becomes a PC-relative ELF relocation.
    struct Datum {
        unsigned section,offset,width,left,right,divisor,fix;
    } values[128];
    unsigned nvalue;
    struct Move { unsigned section,pc,value,group; } moves[64];
    unsigned nmove;
    __device__ bool mov(unsigned section, unsigned pc, unsigned value, unsigned group) {
        if (nmove==64) return false;
        moves[nmove++]={section,pc,value,group};
        return true;
    }
};
