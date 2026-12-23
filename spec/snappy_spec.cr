require "./spec_helper"

private def lcg_bytes(size : Int32, seed : UInt64 = 0x1234_5678_9ABC_DEF0_u64) : Bytes
  state = seed
  Bytes.new(size) do
    state = state &* 6364136223846793005_u64 &+ 1442695040888963407_u64
    ((state >> 33) & 0xFF_u64).to_u8
  end
end

describe Snappy do
  describe ".max_compressed_length" do
    it "matches Google Snappy formula 32 + n + n/6" do
      Snappy.max_compressed_length(0).should eq(32)
      Snappy.max_compressed_length(1).should eq(33)
      Snappy.max_compressed_length(60).should eq(102)
      Snappy.max_compressed_length(65_536).should eq(32 + 65_536 + (65_536 // 6))
      Snappy.max_compressed_length(1_048_576).should eq(32 + 1_048_576 + (1_048_576 // 6))
    end

    it "rejects negative source_len" do
      expect_raises(ArgumentError) { Snappy.max_compressed_length(-1) }
    end
  end

  describe "round-trip compression and decompression" do
    it "handles empty input" do
      compressed = Snappy.compress(Bytes.empty)
      compressed.should eq(Bytes[0_u8])
      Snappy.uncompressed_length(compressed).should eq(0)
      Snappy.uncompressed_length(compressed.to_unsafe, compressed.size).should eq({0, 1})
      Snappy.decompress(compressed).should eq(Bytes.empty)
      Snappy.decompress(Bytes.empty).should eq(Bytes.empty)
    end

    it "handles 1-byte and tiny inputs (1..32 bytes)" do
      (1..32).each do |n|
        data = Bytes.new(n) { |i| ((i * 37 + 13) & 0xFF).to_u8 }
        compressed = Snappy.compress(data)
        Snappy.uncompressed_length(compressed).should eq(n)
        ulen, vbytes = Snappy.uncompressed_length(compressed.to_unsafe, compressed.size)
        ulen.should eq(n)
        vbytes.should eq(1)
        Snappy.decompress(compressed).should eq(data)
      end
    end

    it "handles incompressible random data across sizes" do
      [64, 512, 4_096, 65_536, 70_000, 262_144].each do |n|
        data = lcg_bytes(n, seed: n.to_u64 &* 0x9E37_79B9_7F4A_7C15_u64)
        compressed = Snappy.compress(data)
        compressed.size.should be <= Snappy.max_compressed_length(n)
        Snappy.uncompressed_length(compressed).should eq(n)
        Snappy.decompress(compressed).should eq(data)
      end
    end

    it "achieves high compression ratio on highly repetitive data" do
      # Single repeated byte (exercises offset == 1 RLE copy path)
      zeros = Bytes.new(100_000, 0x41_u8)
      comp_zeros = Snappy.compress(zeros)
      comp_zeros.size.should be < 6_000
      Snappy.decompress(comp_zeros).should eq(zeros)

      # Small period overlapping copies (offsets 2, 3, 5, 7)
      [2, 3, 5, 7, 13].each do |period|
        pattern = Bytes.new(32_768) { |i| ((i % period) + 65).to_u8 }
        comp = Snappy.compress(pattern)
        comp.size.should be < pattern.size // 8
        Snappy.decompress(comp).should eq(pattern)
      end
    end

    it "round-trips 64KB+ and 1MB+ structured text and binary payloads" do
      # Multi-fragment 64KB boundary tests
      [65_535, 65_536, 65_537, 131_072, 1_200_000].each do |n|
        phrase = "The quick brown fox jumps over the lazy dog. 0123456789! ".to_slice
        data = Bytes.new(n) { |i| phrase[i % phrase.size] }
        compressed = Snappy.compress(data)
        compressed.size.should be < n // 4
        ulen, vbytes = Snappy.uncompressed_length(compressed.to_unsafe, compressed.size)
        ulen.should eq(n)
        vbytes.should eq(n < 16_384 ? 2 : 3)
        Snappy.decompress(compressed).should eq(data)
      end
    end

    it "supports zero-alloc compress_into and decompress_into with reusable buffers" do
      data = ("{" + %("id":12345,"name":"alpha-beta-gamma","active":true) + "}\n").to_slice
      big = Bytes.new(data.size * 500)
      500.times { |i| data.copy_to(big[i * data.size, data.size]) }

      comp_buf = Bytes.new(Snappy.max_compressed_length(big.size))
      out_buf = Bytes.new(big.size)
      ht = Slice(UInt16).new(Snappy::HASH_SIZE, 0_u16)

      comp_len = Snappy.compress_into(big, comp_buf)
      out_len = Snappy.decompress_into(comp_buf[0, comp_len], out_buf)
      out_len.should eq(big.size)
      out_buf[0, out_len].should eq(big)

      # With explicit caller-owned hash table
      comp_len2 = Snappy.compress_into(big, comp_buf, hash_table: ht)
      comp_len2.should eq(comp_len)
      out_len2 = Snappy.decompress_into(comp_buf[0, comp_len2], out_buf)
      out_len2.should eq(big.size)
      out_buf[0, out_len2].should eq(big)
    end

    it "decodes hand-crafted copy-4 tags correctly" do
      # Uncompressed len = 10: literal "abcd" (4 bytes), then copy-4 len=6 offset=4 -> "abcdabcdab"
      encoded = Bytes[
        10_u8,       # varint: 10
        (3_u8 << 2), # literal len = 4
        'a'.ord.to_u8, 'b'.ord.to_u8, 'c'.ord.to_u8, 'd'.ord.to_u8,
        3_u8 | ((6 - 1) << 2),  # copy-4, len = 6
        4_u8, 0_u8, 0_u8, 0_u8, # offset = 4 (LE UInt32)
      ]
      Snappy.decompress(encoded).should eq("abcdabcdab".to_slice)
    end
  end

  describe "error handling" do
    it "rejects truncated varint" do
      expect_raises(Snappy::Error, /varint/i) { Snappy.uncompressed_length(Bytes[0x80_u8]) }
      expect_raises(Snappy::Error, /varint/i) { Snappy.decompress(Bytes[0x80_u8, 0x80_u8]) }
    end

    it "rejects overflowing varint" do
      bad = Bytes.new(11, 0x80_u8)
      bad[10] = 0x01_u8
      expect_raises(Snappy::Error, /overflow/i) { Snappy.uncompressed_length(bad) }
      expect_raises(Snappy::Error, /overflow/i) { Snappy.decompress(bad) }

      # Valid 64-bit varint > Int32::MAX (2^32)
      too_big = Bytes[0x80_u8, 0x80_u8, 0x80_u8, 0x80_u8, 0x10_u8]
      expect_raises(Snappy::Error, /overflow/i) { Snappy.uncompressed_length(too_big) }
      expect_raises(Snappy::Error, /overflow/i) { Snappy.decompress(too_big) }
    end

    it "rejects invalid copy offsets (zero, out-of-range, truncated)" do
      # Copy-1 with offset 0
      expect_raises(Snappy::Error, /offset/i) do
        Snappy.decompress(Bytes[8_u8, (3_u8 << 2), 1_u8, 2_u8, 3_u8, 4_u8, 1_u8, 0_u8])
      end

      # Copy-1 with offset > written bytes
      expect_raises(Snappy::Error, /offset/i) do
        Snappy.decompress(Bytes[8_u8, (1_u8 << 2), 1_u8, 2_u8, 1_u8, 10_u8])
      end

      # Copy-2 with offset 0
      expect_raises(Snappy::Error, /offset/i) do
        Snappy.decompress(Bytes[5_u8, 0_u8, 65_u8, 2_u8 | (3_u8 << 2), 0_u8, 0_u8])
      end

      # Copy-4 with huge 32-bit offset
      expect_raises(Snappy::Error, /offset/i) do
        Snappy.decompress(Bytes[5_u8, 0_u8, 65_u8, 3_u8 | (3_u8 << 2), 0xFF_u8, 0xFF_u8, 0xFF_u8, 0xFF_u8])
      end

      # Truncated copy-1 / copy-2 / copy-4
      expect_raises(Snappy::Error, /truncated/i) { Snappy.decompress(Bytes[5_u8, 0_u8, 65_u8, 1_u8]) }
      expect_raises(Snappy::Error, /truncated/i) { Snappy.decompress(Bytes[5_u8, 0_u8, 65_u8, 2_u8, 1_u8]) }
      expect_raises(Snappy::Error, /truncated/i) { Snappy.decompress(Bytes[5_u8, 0_u8, 65_u8, 3_u8, 1_u8, 0_u8]) }
    end

    it "rejects truncated literals and size mismatches" do
      # Literal claims 4 bytes, only 2 present
      expect_raises(Snappy::Error, /truncated/i) { Snappy.decompress(Bytes[4_u8, (3_u8 << 2), 1_u8, 2_u8]) }
      # Header claims 10 bytes, stream only produces 2
      expect_raises(Snappy::Error, /mismatch/i) { Snappy.decompress(Bytes[10_u8, (1_u8 << 2), 1_u8, 2_u8]) }
      # Literal exceeds declared uncompressed length
      expect_raises(Snappy::Error, /exceeds/i) { Snappy.decompress(Bytes[2_u8, (3_u8 << 2), 1_u8, 2_u8, 3_u8, 4_u8]) }
      # Trailing bytes when header says 0
      expect_raises(Snappy::Error) { Snappy.decompress(Bytes[0_u8, 0_u8]) }
    end

    it "rejects undersized destination buffers" do
      data = "hello world repeated hello world repeated".to_slice
      compressed = Snappy.compress(data)
      expect_raises(Snappy::Error) { Snappy.compress_into(data, Bytes.new(4)) }
      expect_raises(Snappy::Error) { Snappy.decompress_into(compressed, Bytes.new(4)) }
    end
  end

  describe "concurrency" do
    it "is thread/fiber-safe under parallel compression and decompression" do
      payloads = Array(Bytes).new(8) do |idx|
        Bytes.new(16_384) { |i| (((i // 7) + idx * 19 + (i % 13)) & 0xFF).to_u8 }
      end
      ch = Channel(Bool).new(8)
      8.times do |idx|
        spawn do
          data = payloads[idx]
          comp_buf = Bytes.new(Snappy.max_compressed_length(data.size))
          out_buf = Bytes.new(data.size)
          ok = true
          20.times do
            clen = Snappy.compress_into(data, comp_buf)
            dlen = Snappy.decompress_into(comp_buf[0, clen], out_buf)
            if dlen != data.size || out_buf[0, dlen] != data
              ok = false
              break
            end
          end
          ch.send(ok)
        end
      end
      8.times { ch.receive.should be_true }
    end
  end
end
