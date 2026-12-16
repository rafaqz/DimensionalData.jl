using DimensionalData, Test, Dates, Statistics, IntervalSets

using DimensionalData.Dimensions
using DimensionalData.Lookups
const DD = DimensionalData

days = DateTime(2000):Day(1):DateTime(2000, 12, 31)
A = DimArray((1:6) * (1:366)', (X(1:0.2:2), Ti(days)))
st = DimStack((a=A, b=A, c=A[X=1]))

@testset "group eltype matches indexed values" begin
    da = rand(X(1:10), Y(1:10))
    grps = groupby(da, X => isodd)
    @test first(grps) isa eltype(grps) # false
end

@testset "groupby name is set" begin
    da = rand(X(1:10), Y(1:10))
    grps = groupby(da, X=>isodd, name="isodd")
    @test name(grps) == "isodd"
end
@testset "manual groupby comparisons" begin
    # Group by month and even/odd Y axis values
    months = DateTime(2000):Month(1):DateTime(2000, 12, 31)
    manualmeans = map(months) do m
        mean(A[Ti=dayofyear(m):dayofyear(m)+daysinmonth(m)-1])
    end
    @test mean.(groupby(A, Ti=>month)) == manualmeans
    combinedmeans = combine(mean, groupby(A, Ti=>month))
    @test combinedmeans isa DimArray
    @test combinedmeans == manualmeans
    manualmeans_st = map(months) do m
        mean(st[Ti=dayofyear(m):dayofyear(m)+daysinmonth(m)-1])
    end
    @test mean.(groupby(st, Ti=>month)) == manualmeans_st
    combinedmeans_st = combine(mean, groupby(st, Ti=>month))
    @test combinedmeans_st isa DimStack{(:a, :b, :c), @NamedTuple{a::Float64, b::Float64, c::Float64}}
    @test collect(combinedmeans_st) == manualmeans_st

    manualsums = mapreduce(hcat, months) do m
        vcat(sum(A[Ti=dayofyear(m):dayofyear(m)+daysinmonth(m)-1, X=1 .. 1.5]), 
             sum(A[Ti=dayofyear(m):dayofyear(m)+daysinmonth(m)-1, X=1.5 .. 2])
        )
    end |> permutedims
    gb_sum = sum.(groupby(A, Ti=>month, X => >(1.5)))
    @test dims(gb_sum, Ti) == Ti(Sampled([1:12...], ForwardOrdered(), Irregular((nothing, nothing)), Points(), NoMetadata()))
    @test dims(gb_sum, X) == X(Sampled([false, true], ForwardOrdered(), Irregular((nothing, nothing)), Points(), NoMetadata()))
    @test gb_sum == manualsums
    combined_sum = combine(sum, groupby(A, Ti=>month, X => >(1.5)))
    @test collect(combined_sum) == manualsums

    manualsums_st = mapreduce(hcat, months) do m
        vcat(sum(st[Ti=dayofyear(m):dayofyear(m)+daysinmonth(m)-1, X=1 .. 1.5]), 
             sum(st[Ti=dayofyear(m):dayofyear(m)+daysinmonth(m)-1, X=1.5 .. 2])
        )
    end |> permutedims
    gb_sum_st = sum.(groupby(st, Ti=>month, X => >(1.5))) 
    @test dims(gb_sum_st, Ti) == Ti(Sampled([1:12...], ForwardOrdered(), Irregular((nothing, nothing)), Points(), NoMetadata()))
    @test gb_sum_st == manualsums_st
    combined_sum_st = combine(sum, groupby(st, Ti=>month, X => >(1.5)))
    @test collect(combined_sum_st) == manualsums_st

    @test_throws ArgumentError groupby(st, Ti=>month, Y=>isodd)
end

@testset "partial reductions in combine" begin
    months = DateTime(2000):Month(1):DateTime(2000, 12, 31)
    using BenchmarkTools
    manualmeans = cat(map(months) do m
        mean(A[Ti=dayofyear(m):dayofyear(m)+daysinmonth(m)-1]; dims=Ti)
    end...; dims=Ti(collect(1:12)))
    combinedmeans = combine(mean, groupby(A, Ti()=>month); dims=Ti())
    @test combinedmeans == manualmeans
end

@testset "bins" begin
    seasons = DateTime(2000):Month(3):DateTime(2000, 12, 31)
    manualmeans = map(seasons) do s
        range = dayofyear(s):dayofyear(s)+daysinmonth(s)+daysinmonth(s+Month(1))+daysinmonth(s+Month(2))-1
        mean(A[Ti=range])
    end
    @test mean.(groupby(A, Ti=>Bins(month, ranges(1:3:12)))) == manualmeans
    @test mean.(groupby(A, Ti=>Bins(month, intervals(1:3:12)))) == manualmeans
    @test mean.(groupby(A, Ti=>Bins(month, 4))) == manualmeans
    @test combine(mean, groupby(A, Ti=>Bins(month, ranges(1:3:12)))) == manualmeans
    @test mean.(groupby(A, Ti=>CyclicBins(month; cycle = 12, step = 3))) == manualmeans
    @test CyclicBins(; step = 3, cycle = 12) === CyclicBins(identity; step = 3, cycle = 12)
end

@testset "dimension matching groupby" begin
    dates = DateTime(2000):Month(1):DateTime(2000, 12, 31)
    xs = 1.0:1:3.0
    B = rand(X(xs; sampling=Intervals(Start())), Ti(dates; sampling=Intervals(Start())))
    gb = groupby(A, B)
    @test size(gb) === size(B) === size(mean.(gb))
    @test parent(lookup(gb, X)) == parent(lookup(B, X)) == parent(lookup(mean.(gb), X))
    manualmeans = mapreduce(hcat, intervals(dates)) do d
        map(intervals(xs)) do x
            mean(A[X=x, Ti=d])
        end
    end
    @test isequal(collect(mean.(gb)), manualmeans)
    @test isequal(mean.(gb), manualmeans)
    @test isequal(combine(mean, gb), manualmeans)
end

@testset "broadcast_dims runs after groupby" begin
    dimlist = (
        Ti(Date("2021-12-01"):Day(1):Date("2022-12-31")),
        X(range(1, 10, length=10)),
        Y(range(1, 5, length=15)),
        Dim{:Variable}(["var1", "var2"])
    )
    data = rand(396, 10, 15, 2)
    A = DimArray(data, dimlist)
    month_length = DimArray(daysinmonth, dims(A, Ti))
    g_tempo = DimensionalData.groupby(month_length, Ti => seasons(; start=December))
    sum_days = sum.(g_tempo, dims=Ti)
    @test sum_days isa DimArray
    weights = map(./, g_tempo, sum_days)
    @test sum_days isa DimArray
    G = DimensionalData.groupby(A, Ti=>seasons(; start=December))
    G_w = broadcast_dims.(*, weights, G)
    @test G_w isa DimArray
    @test G_w[1] isa DimArray
end

@testset "renamed dimensions" begin
    manualmeans = map(DateTime(2000):Month(1):DateTime(2000, 12, 31)) do m
        mean(A[Ti=dayofyear(m):dayofyear(m)+daysinmonth(m)-1])
    end
    gb = groupby(A, Ti => month => :month)
    @test dims(gb) == (format(Dim{:month}(collect(1:12))),)
    @test size(gb) == (12,)
    # Each group keeps its original dimension
    @test name(dims(gb[1], Ti)) == :Ti
    @test size(gb[1]) == size(A[Ti=1:31])
    @test mean.(gb) == manualmeans
    @test combine(mean, gb) == manualmeans
    # `combine` can still reduce over the original dimension name
    manualmeans_x = mapreduce(hcat, DateTime(2000):Month(1):DateTime(2000, 12, 31)) do m
        dropdims(mean(A[Ti=dayofyear(m):dayofyear(m)+daysinmonth(m)-1]; dims=Ti); dims=Ti)
    end
    @test manualmeans_x == collect(combine(mean, gb; dims=Ti))
    @test name(dims(combine(mean, gb; dims=Ti), 2)) == :month
    # Renaming one of several dimensions
    gb2 = groupby(A, Ti => month => :month, X => isodd)
    @test name.(dims(gb2)) == (:month, :X)
    # Unrenamed groupby metadata is unaffected
    @test metadata(groupby(A, Ti=>month))[:groupby] == (:Ti=>month)
    @test metadata(gb)[:groupby] == (:Ti=>(month=>:month))

    @testset "Grouping and renaming the same dimension multiple times" begin
        gb = groupby(A, Ti => year => :year, Ti => month => :month)
        @test name.(dims(gb)) == (:year, :month)
        @test size(gb) == (1, 12)

        tvals = collect(dims(A, Ti))
        for (i, _) in enumerate(dims(gb, :year)), (j, m) in enumerate(dims(gb, :month))
            manual = findall(t -> Dates.year(t) == 2000 && Dates.month(t) == m, tvals)
            @test collect(dims(gb[i, j], Ti)) == tvals[manual]
            @test name(dims(gb[i, j], Ti)) == :Ti
        end

        manualmeans = map(DateTime(2000):Month(1):DateTime(2000, 12, 31)) do m
            mean(A[Ti=dayofyear(m):dayofyear(m)+daysinmonth(m)-1])
        end
        @test vec(mean.(gb)) == manualmeans
        @test vec(combine(mean, gb)) == manualmeans

        # Indexing with only some dims given (e.g. keyword/partial indexing) must
        # still produce real groups, not just slice `dims`/`refdims`
        @test gb[year=1] == gb[1, :]
        @test gb[month=3] == gb[:, 3]
        @test mean.(gb[month=3]) == mean.(gb)[:, 3]

        # Splitting into two groups spanning years actually intersects correctly
        B = DimArray((1:6) * (1:731)', (X(1:0.2:2), Ti(DateTime(2000):Day(1):DateTime(2001, 12, 31))))
        gb2 = groupby(B, Ti => year => :year, Ti => month => :month)
        @test size(gb2) == (2, 12)
        bvals = collect(dims(B, Ti))
        for (i, y) in enumerate(dims(gb2, :year)), (j, m) in enumerate(dims(gb2, :month))
            manual = findall(t -> Dates.year(t) == y && Dates.month(t) == m, bvals)
            @test size(gb2[i, j], 2) == length(manual)
            @test mean(gb2[i, j]) == mean(B[Ti=manual])
        end

        # Each pair's groups are computed independently and then intersected, so
        # any grouper type (including `Bins`/`CyclicBins`/`Lookup`) works when
        # grouping the same dimension more than once, not just plain functions.
        gb3 = groupby(A, Ti => year => :year, Ti => Bins(month, 4) => :season)
        @test size(gb3) == (1, 4)
        for (j, s) in enumerate(dims(gb3, :season))
            manual = findall(t -> Dates.year(t) == 2000 && month(t) in s, tvals)
            @test collect(dims(gb3[1, j], Ti)) == tvals[manual]
        end
    end
end



@testset "Dict and AbstractDimVector as grouping functions" begin
    da = DimArray(1.0:4.0, X(1:4))
    di = Dict(1=>:a, 2=>:b, 3=>:a, 4=>:b)
    gb_dict = groupby(da, X => di)
    @test dims(gb_dict) == (format(X([:a,:b])),)
    @test sum.(gb_dict) == DimArray([4.0, 6.0], X([:a, :b]))

    da_lookup = DimArray([:a,:b,:a,:b,:a], X(1:5))
    gb_arr = groupby(da, X => da_lookup)
    @test sum.(gb_arr) == sum.(gb_dict)

    # Combined with renaming
    gb_dict_r = groupby(da, X => di => :label)
    @test hasdim(gb_dict_r, :label)
    @test sum.(gb_dict_r) == DimArray([4.0, 6.0], Dim{:label}([:a, :b]))
end
