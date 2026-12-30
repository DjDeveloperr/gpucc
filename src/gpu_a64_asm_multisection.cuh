#pragma once
// LLVM emits one section and its relocation section in encounter order.
// Keep label, mapping and section symbol discovery independent of file offsets.
__device__ bool Parser::section_directive(Token op, bool& handled) {
    handled=false;
    auto& parts=a.sections;
    bool push=op.is(".pushsection");
    if (push || op.is(".section")) {
        Cursor args=*this;
        if (!args.take('"')) {
            if (!parts.count) return true;
            if (!push && args.word(".text") && args.done() && !a.secondary && !parts.partial) {
                a.switch_section(0);
                handled=true;
                p=end;
                return true;
            }
            return push && (args.word(".altinstructions") || args.word("__bug_table") ||
                            args.word("__kvm_ex_table") || args.word("__ex_table"));
        }
        const char* begin=args.p;
        Token name=args.token();
        if (name.is(".rodata") || name.is(".export_symbol")) return !parts.count;
        if (name.n<2 || *name.s!='.' || begin!=name.s || args.p==args.end || *args.p++!='"' ||
            !args.take(',') || !args.take('"')) return false;
        begin=args.p;
        Token attr=args.token();
        if (!parts.count && !attr.is("ax")) return true;
        unsigned flags=attr.is("ax") ? 6 : attr.is("a") ? 2 : attr.is("aw") ? 3 : 0;
        if (!flags || attr.s!=begin || args.p==args.end || *args.p++!='"' ||
            (args.take(',') && (!args.take('%') || !args.word("progbits"))) || !args.done() ||
            name.is(".symtab") || name.is(".strtab") || name.is(".bss") ||
            name.is(".altinstructions") || name.is(".rodata.str") || a.secondary ||
            parts.partial || a.data_only() || a.roalign || a.nested_flags || a.nexport) return false;
        if (!parts.count && !parts.add({".text",5},6,0)) return false;
        unsigned id=parts.find(name);
        if (id==parts.count && !parts.add(name,flags,a.nsym)) return false;
        if (parts.items[id].flags!=flags || parts.items[id].kind!=Sections::Code) return false;
        if (push) {
            if (parts.depth==4) return false;
            parts.stack[parts.depth++]=a.stream;
        }
        a.switch_section(id);
        p=end;
        handled=true;
        return true;
    }
    if (!parts.count) return true;
    handled=true;
    if (op.is(".popsection") || op.is(".text")) {
        if (a.secondary || parts.partial || !done()) return false;
        if (op.is(".popsection") && !parts.depth) return false;
        a.switch_section(op.is(".text") ? 0 : parts.stack[--parts.depth]);
        return true;
    }
    if (op.is(".byte") || op.is(".short") || op.is(".long") || op.is(".word") ||
        op.is(".quad") || op.is(".ascii") || op.is(".space")) return section_data(op);
    handled=false;
    return !op.is(".data") && !op.is(".ltorg") && !op.is(".octa") && !op.is(".asciz");
}

__device__ bool Parser::assignment(Token name, bool& handled) {
    auto& parts=a.sections;
    handled=false;
    Cursor c=*this;
    if (!c.take(',')) return false;
    if (c.take('(') && c.word(".") && c.take('-')) {
        auto* origin=a.symbol(c.token(),false);
        unsigned divisor;
        if (!origin || !origin->defined || origin->constant || origin->section!=a.stream ||
            origin->secondary!=a.secondary || !c.take(')') || !c.take('/') ||
            !c.integer(divisor) || !divisor || !c.done() || origin->value>a.location()) return false;
        auto* result=a.symbol(name,true);
        if (!result || result->defined) return false;
        result->defined=result->constant=true;
        result->absolute=result->value=(a.location()-origin->value)/divisor;
        p=end;
        handled=true;
        return true;
    }
    c=*this;
    c.take(',');
    bool minus=c.take('-');
    uint64_t base;
    if (!c.integer(base) || !c.take('+')) return true;
    Token target=c.token();
    if (!target.n || target.numeric() || !c.take('-')) return true;
    Token section=c.token();
    if (section.n<2 || *section.s!='.' || section.local() || !c.done()) return true;
    auto* result=a.symbol(name,true);
    auto* label=a.symbol(target,true);
    if (!result || !label || result->defined || parts.nalias==16 ||
        section.n>=sizeof(parts.aliases[0].section)) return false;
    if (parts.find(section)==parts.count) {
        bool pending=false;
        for (unsigned i=0; i<parts.nalias; ++i)
            if (section.is(parts.aliases[i].section)) pending=true;
        if (!pending && !parts.event(a.nsym,parts.nalias,Sections::Pending)) return false;
    }
    auto& item=parts.aliases[parts.nalias++];
    item.name=unsigned(result-a.symbols);
    item.target=unsigned(label-a.symbols);
    item.base=minus ? 0-base : base;
    for (unsigned i=0; i<section.n; ++i) item.section[i]=section.s[i];
    p=end;
    handled=true;
    return true;
}

__device__ bool Parser::section_data(Token op) {
    auto& parts=a.sections;
    if (a.secondary || !a.map_text(true)) return false;
    auto* data=(uint8_t*)a.buffer(a.stream);
    auto byte=[&](unsigned value) {
        if (a.count+a.nsecondary>=Sections::words) return false;
        data[a.location()]=uint8_t(value);
        if (++parts.partial==4) { ++a.count; parts.partial=0; }
        return true;
    };
    if (op.is(".space")) {
        unsigned n;
        if (!integer(n) || n>4*Sections::words) return false;
        while (n--) if (!byte(0)) return false;
        return true;
    }
    if (op.is(".ascii")) {
        if (!take('"')) return false;
        while (p<end && *p!='"') {
            unsigned v=uint8_t(*p++);
            if (v=='\\') {
                if (p==end) return false;
                char esc=*p++;
                if (esc=='0') {
                    if (p<end && *p>='0' && *p<='7') return false;
                    v=0;
                }
                else if (esc=='x') {
                    if (end-p<2 || !is_xdigit_ch(*p) || !is_xdigit_ch(p[1])) return false;
                    v=0;
                    for (unsigned i=0; i<2; ++i) {
                        char c=*p++;
                        v=16*v+(is_digit_ch(c) ? c-'0' : (c|32)-'a'+10);
                    }
                } else return false;
            }
            if (!byte(v)) return false;
        }
        return take('"');
    }
    unsigned width=op.is(".byte") ? 1 : op.is(".short") ? 2 : op.is(".quad") ? 8 : 4;
    do {
        uint64_t value=0;
        Cursor c=*this;
        bool paren=c.take('(');
        Token name=c.token();
        // Already defined absolute constants can be evaluated immediately.
        // Keep forward references for the second pass through the section.
        auto* left=name.n && !name.numeric() && !name.is(".") ? a.symbol(name,true) : nullptr;
        if (left && !left->constant) {
            if (parts.nvalue==128) return false;
            bool subtract=c.take('-');
            unsigned right=UINT32_MAX, divisor=1;
            if (subtract) {
                Token rhs=c.token();
                if (rhs.is(".")) right=UINT32_MAX-1;
                else {
                    auto* origin=a.symbol(rhs,true);
                    if (!origin || !rhs.local()) return false;
                    right=unsigned(origin-a.symbols);
                }
            }
            if (paren && !c.take(')')) return false;
            if (c.take('/') && (!c.integer(divisor) || !divisor)) return false;
            unsigned fix=UINT32_MAX;
            if (!name.local()) {
                if (a.full_fixups() || (width!=4 && width!=8) || parts.partial ||
                    divisor!=1 || (width==8 && subtract)) return false;
                if (!left->defined) left->global=true;
                fix=a.nfix;
                unsigned type=subtract ? 261 : width==8 ? 257 : 258;
                a.fix[a.nfix++]={a.count,unsigned(left-a.symbols),0,a.line,type,0,false,a.stream};
            }
            parts.values[parts.nvalue++]={a.stream,a.location(),width,unsigned(left-a.symbols),right,divisor,fix};
            p=c.p;
        } else if (!expression(value) || (width<8 && value>>(8*width) &&
                   0-value>(uint64_t(1)<<(8*width-1)))) return false;
        for (unsigned i=0; i<width; ++i) if (!byte(unsigned(value>>(8*i)))) return false;
    } while (take(','));
    return true;
}

__device__ bool Plan::finish_sections() {
    auto& parts=sections;
    if (parts.partial || parts.depth || secondary || alt_field || except_field ||
        nexport || roalign || nested_flags || pushed) return false;
    switch_section(parts.pool);
    if (nliterals) {
        if (alignment<8) alignment=8;
        if ((count&1) && !emit(0)) return false;
        if (!map_text(true)) return false;
        for (unsigned i=0; i<nloads; ++i) {
            auto& load=literal_loads[i];
            buffer(stream)[load.pc]|=(count+2*load.slot-load.pc)<<5;
        }
        for (unsigned i=0; i<nliterals; ++i) {
            auto& item=literals[i];
            auto* s=symbol({item.name,item.n},true);
            if (!s || s->constant || full_fixups()) return false;
            if (!s->defined) s->global=true;
            fix[nfix++]={count,unsigned(s-symbols),0,line,257,0,false,stream};
            if (!emit(0) || !emit(0)) return false;
        }
    }
    switch_section(0);
    unsigned strings=0;
    for (unsigned id=0; id<parts.count; ++id) {
        auto& item=parts.items[id];
        if (item.kind==Sections::Alternatives) {
            item.size=12*nalt;
            item.nrel=nalt*2;
        } else if (item.kind==Sections::Exceptions) {
            item.alignment=kvm_exceptions ? 8 : 4;
            item.size=nexcept*(kvm_exceptions ? 8 : 12);
            item.nrel=nexcept*2;
        } else if (item.kind==Sections::Strings) {
            item.size=rosize;
            strings=id;
        } else {
            auto* code=buffer(id);
            unsigned n=item.secondary;
            for (unsigned i=0; i<n/2; ++i) {
                unsigned lo=Sections::words-n+i, hi=Sections::words-1-i, tmp=code[lo];
                code[lo]=code[hi];
                code[hi]=tmp;
            }
            for (unsigned i=0; i<n; ++i) code[item.size+i]=code[Sections::words-n+i];
            item.size=4*(item.size+n);
        }
    }
    for (unsigned i=0; i<nsym; ++i) {
        auto& s=symbols[i];
        if (s.secondary) {
            auto& item=parts.items[s.section];
            s.value+=item.size-4*item.secondary;
        }
        if ((s.named_label && !s.defined) || s.weak || s.alias) return false;
        if (s.rodata) s.section=strings;
    }
    for (unsigned i=0; i<parts.nalias; ++i) {
        auto& rec=parts.aliases[i];
        auto& label=symbols[rec.target];
        auto& result=symbols[rec.name];
        if (result.defined || !label.defined || label.constant || label.metadata ||
            !Token{rec.section,dev_strlen(rec.section)}.is(parts.items[label.section].name+5)) return false;
        result.constant=result.defined=true;
        result.absolute=rec.base+label.value;
        result.value=unsigned(result.absolute);
    }
    for (unsigned i=0; i<parts.nmove; ++i) {
        auto& m=parts.moves[i];
        auto& word=buffer(m.section)[m.pc];
        uint64_t v=symbols[m.value].absolute;
        if (m.group==2) {
            if (v>>63) { v=~v; word^=1u<<30; }
            if (v>>47) return false;
        }
        word|=(unsigned(v>>(16*m.group))&65535)<<5;
    }
    for (unsigned i=0; i<parts.nvalue; ++i) {
        auto& d=parts.values[i];
        auto& left=symbols[d.left];
        unsigned origin=0;
        if (d.right==UINT32_MAX-1) origin=d.offset;
        else if (d.right!=UINT32_MAX) {
            auto& rhs=symbols[d.right];
            if (!rhs.defined || rhs.constant || rhs.section!=d.section || rhs.metadata) return false;
            origin=rhs.value;
        }
        if (d.fix!=UINT32_MAX) {
            if (d.right!=UINT32_MAX) fix[d.fix].addend=int(d.offset)-int(origin);
            continue;
        }
        if (!left.defined || left.metadata || (left.constant ? d.right!=UINT32_MAX :
            left.section!=d.section || d.right==UINT32_MAX)) return false;
        uint64_t v=left.constant ? left.absolute : uint64_t(left.value)-origin;
        if (d.divisor>1 && v>>63) return false;
        v/=d.divisor;
        if (d.width<8 && v>>(8*d.width) && 0-v>(uint64_t(1)<<(8*d.width-1))) return false;
        auto* data=(uint8_t*)buffer(d.section);
        for (unsigned j=0; j<d.width; ++j) data[d.offset+j]=uint8_t(v>>(8*j));
    }
    for (unsigned i=0; i<nalt+nexcept; ++i) {
        auto& rec=i<nalt ? alternatives[i] : exceptions[i-nalt];
        for (unsigned j=0; j<2; ++j) {
            auto& start=symbols[rec.start[j]];
            if (i<nalt && j && start.global && !start.defined) continue;
            if (!start.defined || start.global || start.constant || start.metadata ||
                start.rodata!=(bug_table && i>=nalt && j==1)) return false;
            parts.items[start.section].referenced=true;
            if (i>=nalt) continue;
            auto& end=symbols[alt_end[i][j]];
            if (end.section!=start.section || !end.defined || start.secondary!=end.secondary ||
                end.value<start.value || end.value-start.value>255) return false;
            rec.data|=(end.value-start.value)<<(16+8*j);
        }
    }
    for (unsigned i=0; i<nfix; ++i) {
        auto& f=fix[i];
        auto& item=parts.items[f.section];
        auto& s=symbols[f.target];
        line=f.line;
        if (s.constant || s.metadata || (!s.global && !s.defined)) return false;
        if (f.secondary) f.pc+=item.size/4-item.secondary;
        if (!s.global && f.width && f.section==s.section) {
            if (s.value&3) return false;
            int delta=int(s.value/4)+f.addend/4-int(f.pc);
            int limit=1<<(f.width-1);
            if (delta < -limit || delta>=limit) return false;
            buffer(f.section)[f.pc]|=(unsigned(delta)&((1u<<f.width)-1))<<(f.width==26 ? 0 : 5);
            f.relocation=0;
        } else {
            if (!f.relocation) return false;
            if (!s.global) parts.items[s.section].referenced=true;
            ++item.nrel;
        }
    }
    count=0;
    for (unsigned i=0; i<parts.count; ++i)
        if (parts.items[i].kind==Sections::Code) count+=parts.items[i].size/4;
    return count!=0;
}

// Section payloads precede the symbol table. Relocation tables follow it
// in section order even though their section headers follow their targets.
__device__ inline unsigned layout_sections(Plan& a, uint8_t* dst, unsigned cap) {
    auto& parts=a.sections;
    auto& names=a.names;
    unsigned str=names.add(".strtab"), sym=names.add(".symtab");
    unsigned data=0,code=0;
    for (unsigned i=0; i<parts.nevent; ++i) {
        if (parts.events[i].type==Sections::Pending) return 0;
        if (!data && parts.events[i].type==Sections::Data) data=names.add("$d");
        if (!code && parts.events[i].type==Sections::Instruction) code=names.add("$x");
    }
    unsigned offset=64, index=2;
    for (unsigned i=0; i<parts.count; ++i) {
        auto& s=parts.items[i];
        s.index=index++;
        s.name_id=names.add(s.name+5);
        if (s.nrel) { ++index; s.rel_id=names.add(s.name); }
        offset=(offset+s.alignment-1)&~(s.alignment-1);
        s.offset=offset;
        offset+=s.size;
    }
    unsigned symidx=index, symoff=(offset+7)&~7u;
    unsigned locals=1;
    for (unsigned i=0; i<parts.nevent; ++i) {
        auto& e=parts.events[i];
        if (e.type!=Sections::Section || parts.items[e.id].referenced) ++locals;
    }
    unsigned first=names.count;
    for (unsigned i=0; i<a.nsym; ++i) {
        auto& s=a.symbols[i];
        if (!s.named_label || s.global) continue;
        names.add(s.name);
        ++locals;
    }
    unsigned globals=names.count, total=locals;
    for (unsigned i=0; i<a.nsym; ++i) {
        auto& s=a.symbols[i];
        if (!s.global) continue;
        s.index=total++;
        names.add(s.name);
    }
    unsigned symsize=total*sizeof(Elf64_Sym_Dev);
    offset=symoff+symsize;
    for (unsigned i=0; i<parts.count; ++i) {
        auto& s=parts.items[i];
        s.reloff=offset;
        offset+=s.nrel*sizeof(Elf64_Rela_Dev);
    }
    if (offset>=cap) return 0;
    unsigned len=names.write((char*)dst+offset,cap-offset,0,names.count,true);
    unsigned shoff=(offset+len+7)&~7u, length=shoff+(symidx+1)*sizeof(Elf64_Shdr_Dev);
    if (!len || length>cap) return 0;
    auto* hdr=(Elf64_Ehdr_Dev*)dst;
    *hdr={{0x7f,'E','L','F',2,1,1},1,183,1,0,0,shoff,0,64,0,0,64,uint16_t(symidx+1),1};
    auto* sec=(Elf64_Shdr_Dev*)(dst+shoff);
    sec[1]={names.offset[str],3,0,0,offset,len,0,0,1,0};
    sec[symidx]={names.offset[sym],2,0,0,symoff,symsize,1,locals,8,sizeof(Elf64_Sym_Dev)};
    auto* tab=(Elf64_Sym_Dev*)(dst+symoff);
    unsigned local=1,event=0;
    for (unsigned i=0; i<=a.nsym; ++i) {
        while (event<parts.nevent && parts.events[event].at==i) {
            auto& e=parts.events[event++];
            auto& item=parts.items[e.id];
            if (e.type==Sections::Section) {
                if (!item.referenced) continue;
                item.symbol=local;
                tab[local++]={0,3,0,uint16_t(item.index),0,0};
            } else {
                unsigned mapping=e.type==Sections::Data ? data : code;
                tab[local++]={names.offset[mapping],0,0,uint16_t(item.index),e.offset,0};
            }
        }
        if (i==a.nsym) break;
        auto& s=a.symbols[i];
        if (!s.global && !s.named_label) continue;
        unsigned name=s.global ? globals+s.index-locals : first++;
        tab[s.global ? s.index : local++]={names.offset[name],uint8_t((s.global ? 16 : 0)|(s.function ? 2 : 0)),
            0,uint16_t(s.constant ? 0xfff1 : s.defined ? parts.items[s.section].index : 0),
            s.constant ? s.absolute : s.value,s.size};
    }
    if (local!=locals || event!=parts.nevent) return 0;
    for (unsigned i=0; i<parts.count; ++i) {
        auto& s=parts.items[i];
        sec[s.index]={names.offset[s.name_id],1,s.flags,0,s.offset,s.size,0,0,s.alignment,
                      s.kind==Sections::Strings ? 1u : 0u};
        auto* out=dst+s.offset;
        if (s.nrel)
            sec[s.index+1]={names.offset[s.rel_id],4,0x40,0,s.reloff,s.nrel*sizeof(Elf64_Rela_Dev),
                            symidx,s.index,8,sizeof(Elf64_Rela_Dev)};
        auto* rel=(Elf64_Rela_Dev*)(dst+s.reloff);
        if (s.kind==Sections::Code) {
            for (unsigned j=0; j<s.size/4; ++j) ((uint32_t*)out)[j]=a.buffer(i)[j];
            unsigned n=0;
            for (unsigned pass=0; pass<=(s.secondary!=0); ++pass) {
                for (unsigned j=0; j<a.nfix; ++j) {
                    auto& f=a.fix[j];
                    if (f.section!=i || f.secondary!=bool(pass) || !f.relocation) continue;
                    auto& target=a.symbols[f.target];
                    unsigned id=target.global ? target.index : parts.items[target.section].symbol;
                    if (!id || n==s.nrel) return 0;
                    rel[n++]={4*f.pc,(uint64_t(id)<<32)|f.relocation,
                              int64_t(target.global ? 0 : target.value)+f.addend};
                }
            }
            if (n!=s.nrel) return 0;
        } else if (s.kind==Sections::Strings) {
            for (unsigned j=0; j<s.size; ++j) out[j]=a.rodata[j];
        } else {
            bool alt=s.kind==Sections::Alternatives;
            unsigned stride=alt || !a.kvm_exceptions ? 12 : 8;
            for (unsigned j=0; j<s.nrel/2; ++j) {
                auto& pair=alt ? a.alternatives[j] : a.exceptions[j];
                if (stride==12)
                    for (unsigned k=0; k<4; ++k) out[j*stride+8+k]=uint8_t(pair.data>>(8*k));
                for (unsigned k=0; k<2; ++k) {
                    auto& target=a.symbols[pair.start[k]];
                    unsigned id=target.global ? target.index : parts.items[target.section].symbol;
                    if (!id) return 0;
                    rel[2*j+k]={j*stride+4*k,(uint64_t(id)<<32)|261,target.value};
                }
            }
        }
    }
    return length;
}
