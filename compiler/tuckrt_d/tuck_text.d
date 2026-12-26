/// The text of a value made of parts: the way Tuck writes it (#365). A list is
/// `[1, 2]`, a record `{x: 1, name: "a"} P`, a variant `{r: 2} Shape.Circle`, an
/// option its value or `none`. What Tuck has no literal for is marked:
/// `<err 7>`, `<ref 0.1>` (its cell and that cell's tenancy), `<fn>`.
///
/// One file for a hosted build and a board (`tuckrt_d_metal`): it takes only
/// what both runtimes have. Its twins are in tuck_rt.nim, tuck_values.odin and
/// c_text.nim; tests/contract/ holds the four to one answer.
module tuck_text;

import rt = tuck_rt;
import std.traits : PointerTarget, isDynamicArray, isPointer, isSomeFunction, isStaticArray;

void tuckPut(ref char[] o, scope const(char)[] s)
{
    foreach (c; s) rt.tuckPush(o, cast(char) c);
}

private void putQuoted(ref char[] o, scope const(char)[] s)
{
    tuckPut(o, `"`);
    foreach (c; s) switch (c)
    {
        case '\\': tuckPut(o, `\\`); break;
        case '"':  tuckPut(o, `\"`); break;
        case '\n': tuckPut(o, `\n`); break;
        case '\t': tuckPut(o, `\t`); break;
        case '\r': tuckPut(o, `\r`); break;
        case '\0': tuckPut(o, `\0`); break;
        default:   rt.tuckPush(o, cast(char) c);
    }
    tuckPut(o, `"`);
}

/// A type's own name: `tuckˑtypeˑP` is `P`.
private string shown(string name)
{
    foreach_reverse (i; 1 .. name.length)
        if (name[i - 1 .. i + 1] == "ˑ") return name[i + 1 .. $];   // two bytes
    return name;
}

private void putNumber(ref char[] o, ulong n)
{
    auto t = rt.toStr(n);
    tuckPut(o, t);
    rt.tuckDrop(t);
}

private bool contains(string words, string word)
{
    foreach (i; 0 .. words.length)
        if (i + word.length <= words.length && words[i .. i + word.length] == word) return true;
    return false;
}

/// The fields of `v`, `{a: 1, b: 2}`. A field `T.tuckEdges` names is the one
/// child a recursive type holds there, kept in a list of one.
private void putFields(T)(ref char[] o, ref T v)
{
    tuckPut(o, "{");
    static foreach (i; 0 .. T.tupleof.length)
    {{
        enum name = __traits(identifier, T.tupleof[i]);
        static if (i > 0) tuckPut(o, ", ");
        tuckPut(o, name);
        tuckPut(o, ": ");
        static if (__traits(hasMember, T, "tuckEdges"))
            enum edge = contains(T.tuckEdges, " " ~ name ~ " ");
        else enum edge = false;
        static if (edge) tuckPutValue(o, v.tupleof[i][0]);
        else tuckPutValue(o, v.tupleof[i]);
    }}
    tuckPut(o, "}");
}

/// Whether `T` is an interface's value: a tag, then a place for each satisfier.
private template isAnyOf(T)
{
    static if (T.tupleof.length < 2) enum isAnyOf = false;
    else enum isAnyOf = __traits(identifier, T.tupleof[0]) == "tag" && is(typeof(T.tupleof[0]) == enum) &&
        __traits(identifier, typeof(T.tupleof[0])) == __traits(identifier, T) ~ "Tag";
}

private void putStruct(T)(ref char[] o, ref T v)
{
    static if (is(T == rt.SlabRef) || is(T == rt.PoolHandle) || is(T == rt.ResourceHandle))
    {
        tuckPut(o, "<ref ");
        putNumber(o, v.slot);
        tuckPut(o, ".");
        putNumber(o, v.gen);
        tuckPut(o, ">");
    }
    else static if (isAnyOf!T)
    {
        static foreach (i; 1 .. T.tupleof.length)
            if (v.tag == i - 1) tuckPutValue(o, v.tupleof[i]);
    }
    else static if (__traits(hasMember, T, "tuckFree"))      // every payload sum has one
    {
        enum name = __traits(identifier, T);
        static foreach (i; 1 .. T.tupleof.length)
            if (tagOf(v.kind) == __traits(identifier, typeof(T.tupleof[i]))[name.length + 1 .. $])
            {
                putFields(o, v.tupleof[i]);
                tuckPut(o, " ");
            }
        tuckPut(o, shown(name));
        tuckPut(o, ".");
        tuckPut(o, tagOf(v.kind));
    }
    else
    {
        enum name = __traits(identifier, T);
        putFields(o, v);
        static if (name.length < 5 || name[0 .. 5] != "TRec_")
        {
            tuckPut(o, " ");
            tuckPut(o, shown(name));
        }
    }
}

private string tagOf(T)(T v)
{
    static foreach (m; __traits(allMembers, T))
        if (v == __traits(getMember, T, m)) return m;
    return "?";
}

/// Whether `T` is a `TuckResult`: a `?T` or a `!T`.
private template isCarrier(T)
{
    static if (is(T == struct) && is(typeof(T.status) == rt.TuckStatus)) enum isCarrier = true;
    else enum isCarrier = false;
}

/// `v` as it is written inside another value: a text in quotes, a tag with its
/// type's name.
void tuckPutValue(T)(ref char[] o, ref T v)
{
    static if (is(T == enum))
    {
        tuckPut(o, shown(__traits(identifier, T)));
        tuckPut(o, ".");
        tuckPut(o, tagOf(v));
    }
    else static if (is(T : const(char)[])) putQuoted(o, v);
    else static if (isStaticArray!T || isDynamicArray!T)
    {
        tuckPut(o, "[");
        foreach (i, ref x; v)
        {
            if (i > 0) tuckPut(o, ", ");
            tuckPutValue(o, x);
        }
        tuckPut(o, "]");
    }
    else static if (isCarrier!T)
    {
        if (v.status == rt.TuckStatus.Absent) tuckPut(o, "none");
        else if (v.status == rt.TuckStatus.Err)
        {
            tuckPut(o, "<err ");
            putNumber(o, v.err);
            tuckPut(o, ">");
        }
        else static if (is(typeof(T.value) == rt.TuckUnit)) tuckPut(o, "ok");
        else tuckPutValue(o, v.value);
    }
    else static if (is(T == struct)) putStruct(o, v);
    else static if (isSomeFunction!T || (isPointer!T && isSomeFunction!(PointerTarget!T))) tuckPut(o, "<fn>");
    else static if (is(T : const(void)*)) tuckPut(o, "<raw>");
    else
    {
        auto t = rt.toStr(v);
        tuckPut(o, t);
        rt.tuckDrop(t);
    }
}

string tuckValueText(T)(ref T v)
{
    char[] o;
    tuckPutValue(o, v);
    auto r = rt.tuckStrOwned(cast(string) o);
    rt.tuckDrop(o);
    return r;
}
