require "json"
require "../src/snappy"

module BenchHarness
  record Result,
    name : String,
    iterations : Int32,
    min_ms : Float64,
    median_ms : Float64,
    p95_ms : Float64,
    ops_per_sec : Float64,
    throughput : Float64,
    unit : String

  def self.run(
    name : String,
    units_per_iter : Float64,
    unit : String,
    warmup : Int32 = 3,
    iterations : Int32 = 15,
    reps : Int32 = 1,
    &block : -> UInt64
  ) : Result
    sink = 0_u64
    warmup.times do
      reps.times { sink &+= yield }
    end

    samples = Array(Float64).new(iterations)
    iterations.times do
      t0 = Time.instant
      reps.times { sink &+= yield }
      elapsed_ms = (Time.instant - t0).total_milliseconds / reps.to_f64
      samples << elapsed_ms
    end

    raise "unreachable" if sink == 0xDEAD_BEEF_CAFE_BABE_u64 && samples.empty?

    sorted = samples.sort
    n = sorted.size
    min_ms = sorted.first
    median_ms = n.odd? ? sorted[n // 2] : (sorted[n // 2 - 1] + sorted[n // 2]) / 2.0
    p95_idx = Math.min(n - 1, ((0.95 * n).ceil.to_i - 1).clamp(0, n - 1))
    p95_ms = sorted[p95_idx]
    ops_per_sec = median_ms > 0.0 ? 1000.0 / median_ms : 0.0
    throughput = units_per_iter * ops_per_sec

    Result.new(name, iterations, min_ms, median_ms, p95_ms, ops_per_sec, throughput, unit)
  end

  private def self.round_ms(v : Float64) : Float64
    v < 0.1 ? v.round(6) : v.round(4)
  end

  def self.emit(shard : String, results : Array(Result), json_mode : Bool) : Nil
    if json_mode
      JSON.build(STDOUT) do |json|
        json.object do
          json.field "shard", shard
          json.field "benchmarks" do
            json.array do
              results.each do |r|
                json.object do
                  json.field "name", r.name
                  json.field "iterations", r.iterations
                  json.field "min_ms", round_ms(r.min_ms)
                  json.field "median_ms", round_ms(r.median_ms)
                  json.field "p95_ms", round_ms(r.p95_ms)
                  json.field "ops_per_sec", r.ops_per_sec.round(2)
                  json.field "throughput", r.throughput.round(3)
                  json.field "unit", r.unit
                end
              end
            end
          end
        end
      end
      STDOUT.puts
    else
      puts "=== #{shard} ==="
      printf "%-30s %5s %10s %10s %10s %12s %18s\n",
        "Benchmark", "Iters", "Min (ms)", "Med (ms)", "P95 (ms)", "Ops/s", "Throughput"
      puts "-" * 101
      results.each do |r|
        printf "%-30s %5d %10.4f %10.4f %10.4f %12.1f %12.2f %s\n",
          r.name, r.iterations, r.min_ms, r.median_ms, r.p95_ms, r.ops_per_sec, r.throughput, r.unit
      end
    end
  end
end

json_mode = ARGV.includes?("--json")
quick_mode = ARGV.includes?("--quick")
iters = quick_mode ? 5 : 15
scale = quick_mode ? 1 : 4

# Realistic JSON-like text payload (64 KiB and 1 MiB)
line = %({"ts":1711234567890,"level":"INFO","service":"ingest-worker-04","msg":"processed batch ok","rows":4096}\n).to_slice
buf_64k = Bytes.new(65_536) { |i| line[i % line.size] }
buf_1m = Bytes.new(1_048_576) { |i| line[i % line.size] }

comp_buf_64k = Bytes.new(Snappy.max_compressed_length(buf_64k.size))
comp_buf_1m = Bytes.new(Snappy.max_compressed_length(buf_1m.size))
out_buf_64k = Bytes.new(buf_64k.size)
out_buf_1m = Bytes.new(buf_1m.size)
ht = Slice(UInt16).new(Snappy::HASH_SIZE, 0_u16)

comp_64k = Snappy.compress(buf_64k)
comp_1m = Snappy.compress(buf_1m)

results = [] of BenchHarness::Result

results << BenchHarness.run("snappy_compress_into_64k", 65_536.0 / 1_000_000.0, "MB/s", iterations: iters, reps: 200 * scale) do
  Snappy.compress_into(buf_64k, comp_buf_64k, hash_table: ht).to_u64
end

results << BenchHarness.run("snappy_decompress_into_64k", 65_536.0 / 1_000_000.0, "MB/s", iterations: iters, reps: 400 * scale) do
  Snappy.decompress_into(comp_64k, out_buf_64k).to_u64
end

results << BenchHarness.run("snappy_compress_into_1m", 1_048_576.0 / 1_000_000.0, "MB/s", iterations: iters, reps: 15 * scale) do
  Snappy.compress_into(buf_1m, comp_buf_1m, hash_table: ht).to_u64
end

results << BenchHarness.run("snappy_decompress_into_1m", 1_048_576.0 / 1_000_000.0, "MB/s", iterations: iters, reps: 30 * scale) do
  Snappy.decompress_into(comp_1m, out_buf_1m).to_u64
end

BenchHarness.emit("snappy", results, json_mode)
