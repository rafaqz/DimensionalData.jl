"""
    DimGroupByArray <: AbstractDimArray

`DimGroupByArray` is essentially a `DimArray` but holding
the results of a `groupby` operation.

Its dimensions are the sorted results of the grouping functions
used in `groupby`.

This wrapper allows for specialisations on later broadcast or
reducing operations, e.g. for chunk reading with DiskArrays.jl,
because we know the data originates from a single array.
"""
struct DimGroupByArray{T,N,D,R,A,Na,Me} <: AbstractRebuildableDimArrayGenerator{T,N,D,R}
    _data::A
    dims::D
    refdims::R
    name::Na
    metadata::Me
end
function DimGroupByArray(_data::A, dims::D, refdims::R, name::Na, metadata::Me) where {D,R,A,Na,Me}
    T = typeof(view(_data, firstgroupinds(dims)...))
    N = length(dims) 
    DimGroupByArray{T,N,D,R,A,Na,Me}(_data, dims, refdims, name, metadata)
end
function DimGroupByArray(data::AbstractArray, dims::Union{Tuple,NamedTuple};
    refdims=(), name=NoName(), metadata=NoMetadata()
)
    DimGroupByArray(data, format(dims, data), refdims, name, metadata)
end

name(A::DimGroupByArray) = A.name
metadata(A::DimGroupByArray) = A.metadata
refdims(A::DimGroupByArray) = A.refdims

# Dimension may have been renamed - original name is stored in metadata
_origdim(d::Dimension) = metadata(d) isa Dimension ? rebuild(metadata(d), val(d)) : d

function groupinds(A::DimGroupByArray, I::Integer...)
    D = groupinds(map(_origdim, dims(A)), I...)
    # And the indices in refdims
    R = map(refdims(A)) do d
        rebuild(d, only(hiddenparent(d)))
    end
    # And combine them, dim indexing will fix the order later
    return (D..., R...)
end
function groupinds(dims::MaybeDimTuple, I::Integer...)
    map(dims, I) do d, i
        rebuild(d, hiddenparent(d)[i])
    end
end

firstgroupinds(dims::MaybeDimTuple) =
    groupinds(map(_origdim, dims), ntuple(_ -> 1, length(dims))...)

@inline function rebuild(
    A::DimGroupByArray, data::AbstractArray, dims::Tuple, refdims::Tuple, name, metadata
)
    # Rebuild as a regular DimArray
    dimconstructor(dims)(data, dims, refdims, name, metadata)
end
@inline function rebuild(A::DimGroupByArray;
    data=parent(A), dims=dims(A), refdims=refdims(A), name=name(A), metadata=metadata(A)
)
    rebuild(A, data, dims, refdims, name, metadata) # Rebuild as a regular DimArray
end

Base.size(A::DimGroupByArray) = map(length, dims(A))

@propagate_inbounds function Base.getindex(A::DimGroupByArray, i1::Integer, i2::Integer, Is::Integer...)
    I = (i1, i2, Is...)
    return view(A._data, groupinds(A, I...)...)
end
# Dispatch to avoid linear indexing in multidimensional DimIndices
@propagate_inbounds Base.getindex(A::DimGroupByArray{<:Any,1}, i::Integer) =
    view(A._data, groupinds(A, i)...)
@propagate_inbounds Base.getindex(A::DimGroupByArray{<:Any,0}) =
    view(A._data, groupinds(A)...)

function Base.summary(io::IO, A::DimGroupByArray{T,N}) where {T<:AbstractArray{T1,N1},N} where {T1,N1}
    print_ndims(io, size(A))
    print(io, string(nameof(typeof(A)), "{$(nameof(T)){$T1,$N1},$N}"))
end

function show_after(io::IO, mime, A::DimGroupByArray)
    displayheight, displaywidth = displaysize(io)
    blockwidth = get(io, :blockwidth, 0)
    separatorwidth = min(displaywidth - 2, textwidth(sprint(summary, A)) + 2)
    if length(A) > 0 && isdefined(parent(A), 1)
        x = A[1]
        sorteddims = (dims(A)..., otherdims(x, dims(A))...)
        colordims = dims(map(rebuild, sorteddims, ntuple(dimcolor, Val(length(sorteddims)))), dims(x))
        colors = collect(map(val, colordims))
        lines, new_blockwidth, _ = print_dims_block(io, mime, basedims(x);
            displaywidth, blockwidth, separatorwidth, label="group dims", colors
        )
        A1 = map(x -> DimSummariser(x, colors), A)
        ctx = IOContext(io,
            :blockwidth => blockwidth,
            :displaysize => (displayheight - lines, displaywidth)
        )
        show_after(ctx, mime, A1)
    else
        A1 = map(eachindex(A)) do i
            isdefined(parent(A), i) ? DimSummariser(A[i], colors) : Base.undef_ref_str 
        end
        ctx = IOContext(io, :blockwidth => blockwidth)
        show_after(ctx, mime, parent(A))
    end
    return nothing
end

mutable struct DimSummariser{T}
    obj::T
    colors::Vector{Int}
end
function Base.show(io::IO, s::DimSummariser)
    print_ndims(io, size(s.obj); colors=s.colors)
    print(io, string(nameof(typeof(s.obj))))
end
Base.alignment(io::IO, s::DimSummariser) = (textwidth(sprint(show, s)), 0)


abstract type AbstractBins <: Function end

(bins::AbstractBins)(x) = bins.f(x)

# A grouping "function": a `Base.Callable` (including `Bins`/`CyclicBins`), or
# a `Dict`/`AbstractDimVector` used to map lookup values to group labels.
const Grouper = Union{Base.Callable,AbstractDict,AbstractDimVector}
# A grouper paired with a new name for the resulting group dimension,
# e.g. the `month => :month` part of `Ti => month => :month`.
const RenamedGrouper = Pair{<:Grouper,Symbol}

"""
    Bins(f, bins; labels, pad)
    Bins(bins; labels, pad)

Specify bins to reduce groups after applying function `f`.

- `f`: a grouping function of the lookup values, by default `identity`.
- `bins`:
   * an `Integer` will divide the group values into equally spaced sections.
   * an `AbstractArray` of values will be treated as exact
       matches for the return value of `f`. For example, `1:3` will create 3 bins - 1, 2, 3.
   * an `AbstractArray` of `IntervalSets.Interval` can be used to
       explicitly define the intervals. Overlapping intervals have undefined behaviour.

## Keywords

- `pad`: fraction of the total interval to pad at each end when `Bins` contains an
   `Integer`. This avoids losing the edge values. Note this is a messy solution -
   it will often be prefereble to manually specify a `Vector` of chosen `Interval`s
   rather than relying on passing an `Integer` and `pad`.
- `labels`: a list of descriptive labels for the bins. The labels need to have the same length as `bins`.

When the return value of `f` is a tuple, binning is applied to the _last_ value of the tuples.
"""
struct Bins{F<:Callable,B<:Union{Integer,AbstractVector,Tuple},L,P} <: AbstractBins
    f::F
    bins::B
    labels::L
    pad::P
end
Bins(bins; labels=nothing, pad=0.001) = Bins(identity, bins, labels, pad)
Bins(f, bins; labels=nothing, pad=0.001) = Bins(f, bins, labels, pad)

Base.show(io::IO, bins::Bins) =
    println(io, nameof(typeof(bins)), "(", bins.f, ", ", bins.bins, ")")

abstract type AbstractCyclicBins end

"""
    CyclicBins(f; cycle, start, step, labels)

Cyclic bins to reduce groups after applying function `f`. Groups can wrap around
the cycle. This is used for grouping in [`seasons`](@ref), [`months`](@ref)
and [`hours`](@ref) but can also be used for custom cycles.

- `f`: a grouping function of the lookup values, by default `identity`.

## Keywords

- `cycle`: the length of the cycle, in return values of `f`.
- `start`: the start of the cycle: a return value of `f`.
- `step` the number of sequential values to group.
- `labels`: either a vector of labels matching the number of groups, 
    or a function that generates labels from `Vector{Int}` of the selected bins.

When the return value of `f` is a tuple, binning is applied to the _last_ value of the tuples.
"""
struct CyclicBins{F,C,Sta,Ste,L} <: AbstractBins
    f::F
    cycle::C
    start::Sta
    step::Ste
    labels::L
end
CyclicBins(f; cycle, step, start=1, labels=nothing) = CyclicBins(f, cycle, start, step, labels)
CyclicBins(; kw...) = CyclicBins(identity; kw...)

Base.show(io::IO, bins::CyclicBins) =
    println(io, nameof(typeof(bins)), "(", bins.f, "; ", join(map(k -> "$k=$(getproperty(bins, k))", (:cycle, :step, :start)), ", "), ")")

yearhour(x) = year(x), hour(x)

"""
    seasons(; [start=Dates.December, labels])

Generates `CyclicBins` for three month periods.

## Keywords

- `start`: By default seasons start in December, but any integer `1:12` can be used.
- `labels`: either a vector of four labels, or a function that generates labels from `Vector{Int}` of the selected quarters.
"""
seasons(; start=December, kw...) = months(3; start, kw...)

"""
    months(step; [start=Dates.January, labels])

Generates `CyclicBins` for grouping to arbitrary month periods. 
These can wrap around the end of a year.

- `step` the number of months to group.

## Keywords

- `start`: By default months start in January, but any integer `1:12` can be used.
- `labels`: either a vector of labels matching the number of groups, 
    or a function that generates labels from `Vector{Int}` of the selected months.
"""
months(step; start=January, labels=Dict(1:12 .=> monthabbr.(1:12))) = CyclicBins(month; cycle=12, step, start, labels)

"""
    hours(step; [start=0, labels])

Generates `CyclicBins` for grouping to arbitrary hour periods. 
These can wrap around the end of the day.

- `steps` the number of hours to group.

## Keywords

- `start`: By default seasons start at `0`, but any integer `1:24` can be used.
- `labels`: either a vector of four labels, or a function that generates labels
    from `Vector{Int}` of the selected hours of the day.
"""
hours(step; start=0, labels=nothing) = CyclicBins(hour; cycle=24, step, start, labels)

"""
    groupby(A::Union{AbstractDimArray,AbstractDimStack}, dims::Pair...; name=:groupby)
    groupby(A::Union{AbstractDimArray,AbstractDimStack}, dims::Dimension{<:Callable}...; name=:groupby)

Group `A` by grouping functions or [`Bins`](@ref) over multiple dimensions.

## Arguments

- `A`: any `AbstractDimArray` or `AbstractDimStack`.
- `dims`: `Pair`s such as `groups = groupby(A, :dimname => groupingfunction)` or wrapped
  [`Dimension`](@ref)s like `groups = groupby(A, DimType(groupingfunction))`. Instead of
  a grouping function [`Bins`](@ref), a `Dict` or an `AbstractDimVector` can be used to
  map each lookup value to a group label. The grouped dimension can be renamed by pairing
  the grouping function/`Dict`/`AbstractDimVector` with the new name, e.g.
  `groupby(A, :dimname => groupingfunction => :newname)`.

## Keywords

- `name`: name that is applied to the resulting [`DimGroupByArray`](@ref)

## Return value

A [`DimGroupByArray`](@ref) is returned, which is basically a regular `AbstractDimArray`
but holding the grouped `AbstractDimArray` or `AbstractDimStack`. Its `dims`
hold the sorted values returned by the grouping function/s.

Base julia and package methods work on `DimGroupByArray` as for any other
`AbstractArray` of `AbstractArray`.

It is common to broadcast or `map` a reducing function over groups,
such as `mean` or `sum`, like `mean.(groups)` or `map(mean, groups)`.
This will return a regular `DimArray`, or `DimGroupByArray` if `dims`
keyword is used in the reducing function or it otherwise returns an
`AbstractDimArray` or `AbstractDimStack`.

# Example

Group some data along the time dimension:

```jldoctest groupby; setup = :(using Random; Random.seed!(123))
julia> using DimensionalData, Dates

julia> A = rand(X(1:0.1:20), Y(1:20), Ti(DateTime(2000):Day(3):DateTime(2003)));

julia> groups = groupby(A, Ti => month) # Group by month
┌ 12-element DimGroupByArray{DimArray{Float64,3},1} ┐
├───────────────────────────────────────────────────┴──────── dims ┐
  ↓ Ti Sampled{Int64} [1, …, 12] ForwardOrdered Irregular Points
├──────────────────────────────────────────────────────── metadata ┤
  Dict{Symbol, Any} with 1 entry:
  :groupby => :Ti=>month
├───────────────────────────────────────────────────┴── group dims ┐
  ↓ X, → Y, ↗ Ti
└──────────────────────────────────────────────────────────────────┘
  1  191×20×32 DimArray
  2  191×20×28 DimArray
  ⋮
 12  191×20×31 DimArray
```

And take the mean:

```jldoctest groupby; setup = :(using Statistics)
julia> groupmeans = mean.(groups) # Take the monthly mean
┌ 12-element DimArray{Float64, 1} ┐
├─────────────────────────────────┴────────────────────────── dims ┐
  ↓ Ti Sampled{Int64} [1, …, 12] ForwardOrdered Irregular Points
└──────────────────────────────────────────────────────────────────┘
  1  0.500064
  2  0.499762
  3  0.500083
  4  0.499985
  5  0.500511
  ⋮
  8  0.500257
  9  0.500868
 10  0.500874
 11  0.498704
 12  0.50047
```

Calculate daily anomalies from the monthly mean. Notice we map a broadcast
`.-` rather than `-`. This is because the size of the arrays to not
match after application of `mean`.

```jldoctest groupby
julia> map(.-, groupby(A, Ti=>month), mean.(groupby(A, Ti=>month), dims=Ti));
```

Or do something else with Y:

```jldoctest groupby
julia> groupmeans = mean.(groupby(A, Ti=>month, Y=>isodd))
┌ 12×2 DimArray{Float64, 2} ┐
├───────────────────────────┴──────────────────────────────── dims ┐
  ↓ Ti Sampled{Int64} [1, …, 12] ForwardOrdered Irregular Points,
  → Y Sampled{Bool} [false, true] ForwardOrdered Irregular Points
└──────────────────────────────────────────────────────────────────┘
  ↓ →  false         true
  1        0.499594     0.500533
  2        0.498145     0.501379
  3        0.499871     0.500296
  4        0.500921     0.49905
  ⋮
  9        0.500715     0.501021
 10        0.501105     0.500644
 11        0.498606     0.498801
 12        0.501643     0.499298
```

A `Dict` or `AbstractDimVector` can be used instead of a grouping function,
to map each lookup value directly to a group label:

```jldoctest groupby
julia> ygroups = Dict(y => (y <= 10 ? :low : :high) for y in 1:20);

julia> dims(groupby(A, Y => ygroups))
(↓ Y Categorical{Symbol} [:high, :low] ForwardOrdered,)
```

The grouped dimension can be renamed by pairing the grouping function with
the new name:

```jldoctest groupby
julia> groupby(A, Ti => month => :month)
┌ 12-element DimGroupByArray{DimArray{Float64,3},1} ┐
├───────────────────────────────────────────────────┴─────────── dims ┐
  ↓ month Sampled{Int64} [1, …, 12] ForwardOrdered Irregular Points
├─────────────────────────────────────────────────────────── metadata ┤
  Dict{Symbol, Any} with 1 entry:
  :groupby => :Ti=>(month=>:month)
├───────────────────────────────────────────────────┴───── group dims ┐
  ↓ X, → Y, ↗ Ti
└─────────────────────────────────────────────────────────────────────┘
  1  191×20×32 DimArray
  2  191×20×28 DimArray
  ⋮
 12  191×20×31 DimArray
```

Renaming only affects the group dimension itself - each group still has
its original `Ti` dimension, and [`combine`](@ref) can still be told to
reduce over it by its original name:

```jldoctest groupby
julia> combine(mean, groupby(A, Ti => month => :month); dims=Ti) isa DimArray
true
```
"""
DataAPI.groupby(A::DimArrayOrStack, x; name=:groupby) = groupby(A, dims(x); name)
DataAPI.groupby(A::DimArrayOrStack, dimfuncs::Dimension...; name=:groupby) = groupby(A, dimfuncs; name)
function DataAPI.groupby(
    A::DimArrayOrStack,
    p1::Pair{<:Any,<:Union{Grouper,RenamedGrouper}},
    ps::Pair{<:Any,<:Union{Grouper,RenamedGrouper}}...;
    name=:groupby
)
    grouppairs = (p1, ps...)
    dimfuncs = map(grouppairs) do (d, v)
        # The grouping function/Dict/AbstractDimVector, and the (possibly
        # renamed) target dimension - defaulting to the current dimension.
        f, newdim = v isa Pair ? v : (v, d)
        rebuild(basedims(d), f) => basedims(newdim)
    end
    return groupby(A, dimfuncs; name)
end
DataAPI.groupby(A::DimArrayOrStack, dimfuncs::DimTuple; name=:groupby) =
    groupby(A, dimfuncs .=> basedims(dimfuncs); name)
function DataAPI.groupby(
    A::DimArrayOrStack, dimfuncs::Tuple{Vararg{Pair}}; name=:groupby
)
    length(otherdims(first.(dimfuncs), dims(A))) > 0 &&
        Dimensions._extradimserror(otherdims(first.(dimfuncs), dims(A)))

    # Get groups for each dimension, renaming as needed
    group_dims = map(dimfuncs) do (d, newdim)
        gd = _group_indices(dims(A, d), val(d))
        if hasdim((gd,), newdim)
            gd
        else
            rebuild(basedims(newdim), rebuild(lookup(gd); metadata=basedims(gd)))
        end
    end
    # Put the groupby query in metadata
    meta = map(dimfuncs) do (d, newdim)
        hasdim((d,), newdim) ? (DD.name(d) => val(d)) : (DD.name(d) => val(d) => DD.name(newdim))
    end
    metadata = Dict{Symbol,Any}(:groupby => length(meta) == 1 ? only(meta) : meta)
    # Return a DimGroupByArray
    return DimGroupByArray(A, map(format, group_dims), (), name, metadata)
end

# An array that holds another secret array that is indexed along with it.
# We use this to put groupings inside lookups so they are handled by `slicedims`
struct HiddenVector{T,A<:AbstractArray{T,1},H<:AbstractArray{<:Any,1}} <: AbstractArray{T,1}
    data::A
    hidden::H
end

Base.getindex(A::HiddenVector, i::Int) = getindex(A.data, i)
Base.view(A::HiddenVector, i::Int) = 
    HiddenVector(view(A.data, i...), view(A.hidden, i))
for f in (:view, :getindex)
    @eval Base.$f(A::HiddenVector, i::Union{Colon,AbstractArray}) =
        HiddenVector(Base.$f(A.data, i), Base.$f(A.hidden, i))
end
Base.parent(A::HiddenVector) = A.hidden
Base.size(A::HiddenVector) = size(A.data)

hiddenparent(A::HiddenVector) = A.hidden
hiddenparent(A::Dimension) = hiddenparent(parent(A))
hiddenparent(A::AbstractArray) = hiddenparent(parent(A))
hiddenparent(A::Array) = error("HiddenVector not found")

# Define the groups and find all the indices for values that fall in them
function _group_indices(dim::Dimension, f::Base.Callable; labels=nothing)
    orig_lookup = lookup(dim)
    k1 = f(first(orig_lookup))
    # TODO: using a Dict here is a bit slow
    indices_dict = Dict{typeof(k1),Vector{Int}}()
    for (i, x) in enumerate(orig_lookup)
         k = f(x)
         inds = get!(() -> Int[], indices_dict, k)
         push!(inds, i)
    end
    ps = sort!(collect(pairs(indices_dict)))
    lookupvals = _maybe_label(labels, first.(ps))
    indices = last.(ps)
    # We combine lookup values and indices into on array
    lookup_and_indices = HiddenVector(lookupvals, indices)
    # And wrap and format them as a dimension
    return format(rebuild(dim, lookup_and_indices))
end
function _group_indices(dim::Dimension, group_lookup::Lookup; labels=nothing)
    orig_lookup = lookup(dim)
    indices = map(_ -> Int[], 1:length(group_lookup))
    for (i, v) in enumerate(orig_lookup)
        n = selectindices(group_lookup, Contains(v); err=Lookups._False())
        isnothing(n) || push!(indices[n], i)
    end
    lookupvals = if isnothing(labels)
        group_lookup
    else
        _maybe_label(labels, group_lookup)
    end
    # We combine lookup values and indices into on array
    lookup_and_indices = HiddenVector(lookupvals, indices)
    # And wrap and format them as a dimension
    return format(rebuild(dim, lookup_and_indices))
end
function _group_indices(dim::Dimension, bins::AbstractBins; labels=bins.labels)
    l = lookup(dim)
    # Apply the function first unless its `identity`
    transformed = bins.f == identity ? parent(l) : map(bins.f, parent(l))
    # Calculate the bin groups
    groups = if eltype(transformed) <: Tuple
        # Get all values of the tuples but the last one and take the union
        outer_groups = union!(map(t -> t[1:end-1], transformed))
        inner_groups = _groups_from(transformed, bins)
        # Combine the groups
        mapreduce(vcat, outer_groups) do og
            map(ig -> (og..., ig), inner_groups)
        end
    else
        _groups_from(transformed, bins)
    end
    group_lookup = lookup(format(rebuild(dim, groups)))
    transformed_lookup = rebuild(dim, transformed)

    # Call the Lookup version to do the work using selectors
    return _group_indices(transformed_lookup, group_lookup; labels)
end
_group_indices(dim::Dimension, d::AbstractDict; labels=nothing) =
    _group_indices(dim, Base.Fix1(getindex, d); labels)
_group_indices(dim::Dimension, g::AbstractDimVector; labels=nothing) =
    _group_indices(dim, x -> g[At(x)]; labels)

# Get a vector of intervals for the bins
_groups_from(_, bins::Bins{<:Any,<:AbstractArray}) = bins.bins
function _groups_from(transformed, bins::Bins{<:Any,<:Integer})
    # With an Integer, we calculate evenly-spaced bins from the extreme values
    a, b = extrema(last, transformed)
    # pad a tiny bit so the top open interval includes the top value (xarray also does this)
    b_p = b + (b - a) * bins.pad
    # Create a range
    rng = range(IntervalSets.Interval{:closed,:open}(a, b_p), bins.bins)
    # Return a Vector of Interval{:closed,:open} for the range
    return IntervalSets.Interval{:closed,:open}.(rng, rng .+ step(rng))
end
function _groups_from(_, bins::CyclicBins)
    map(bins.start:bins.step:bins.start+bins.cycle-1) do g
        map(0:bins.step-1) do n
            rem(n + g - 1, bins.cycle) + 1
        end
    end
end

_maybe_label(vals) = vals
_maybe_label(f::Function, vals) = f.(vals)
_maybe_label(::Nothing, vals) = vals
function _maybe_label(labels::AbstractArray, vals)
    @assert length(labels) == length(vals)
    return labels
end
function _maybe_label(labels::Dict, vals)
    map(vals) do val
        if haskey(labels, val)
            labels[val]
        else
            Symbol(join(map(v -> string(labels[v]), val), '_'))
        end
    end
end

"""
    intervals(A::AbstractRange)

Generate a `Vector` of `UnitRange` with length `step(A)`
"""
intervals(rng::AbstractRange) =
    IntervalSets.Interval{:closed,:open}.(rng, rng .+ step(rng))

"""
    ranges(A::AbstractRange{<:Integer})

Generate a `Vector` of `UnitRange` with length `step(A)`
"""
ranges(rng::AbstractRange{<:Integer}) = map(x -> x:x+step(rng)-1, rng)

"""
    combine(f::Function, gb::DimGroupByArray; dims=:)

Combine the `DimGroupByArray` using function `f` over the group dimensions.
Unlike broadcasting a reducing function over a `DimGroupByArray`, this function
always returns a new flattened `AbstractDimArray` even where not all dimensions 
are reduced. It will also work over grouped `AbstractDimStack`.

If `dims` is given, it will combine only the dimensions in `dims`, the 
others will be present in the final array. Note that all grouped dimensions
must be reduced and included in `dims`.

The reducing function `f` must also accept a `dims` keyword.

# Example

```jldoctest groupby
````
"""
function combine(f::Function, gb::DimGroupByArray{G}; dims=:) where G
    rawdims = map(_origdim, DD.dims(gb))
    targetdims = DD.commondims(first(gb), dims)
    all(hasdim(first(gb), targetdims)) || throw(ArgumentError("dims must be a subset of the groupby dimensions"))
    all(hasdim(targetdims, rawdims)) || throw(ArgumentError("grouped dimensions $(DD.basedims(gb)) must be included in dims"))
    # This works for both arrays and stacks
    # Combine the remaining dimensions after reduction and the group dimensions
    destdims = (otherdims(DD.dims(first(gb)), dims)..., DD.dims(gb)...)
    # Get the output eltype 
    T = Base.promote_op(f, G)
    # Create a output array with the combined dimensions
    dest = similar(first(gb), T, destdims)
    for D in DimIndices(gb)
        if all(hasdim(targetdims, DD.dims(first(gb))))
            # Assigned reduced scalar to dest
            dest[D...] = f(gb[D])
        else
            # Reduce with `f` and drop length 1 dimensions
            xs = dropdims(f(gb[D]; dims); dims)
            # Broadcast the reduced array to dest
            broadcast_dims!(identity, view(dest, D...), xs)
        end
    end
    return dest
end
