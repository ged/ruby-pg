# -*- rspec -*-
# encoding: utf-8

require_relative 'helpers'

require 'pg'
require "objspace"

describe PG do

	it "knows what version of the libpq library is loaded" do
		expect( PG.library_version ).to be_an( Integer )
		expect( PG.library_version ).to be >= 90100
	end

	it "can format the pg version" do
		expect( PG.version_string ).to be_an( String )
		expect( PG.version_string ).to match(/PG \d+\.\d+\.\d+/)
		expect( PG.version_string(true) ).to be_an( String )
		expect( PG.version_string(true) ).to match(/PG \d+\.\d+\.\d+/)
	end

	it "can select which of both security libraries to initialize" do
		# This setting does nothing here, because there is already a connection
		# to the server, at this point in time.
		PG.init_openssl(false, true)
		PG.init_openssl(1, 0)
	end

	it "can select whether security libraries to initialize" do
		# This setting does nothing here, because there is already a connection
		# to the server, at this point in time.
		PG.init_ssl(false)
		PG.init_ssl(1)
	end


	it "knows whether or not the library is threadsafe" do
		expect( PG ).to be_threadsafe()
	end

	it "tells about the libpq library path" do
		expect( PG::POSTGRESQL_LIB_PATH ).to include("/")
	end

	it "can #connect" do
		c = PG.connect(@conninfo)
		expect( c ).to be_a_kind_of( PG::Connection )
		c.close
	end

	it "can #connect with block" do
		bres = PG.connect(@conninfo) do |c|
			res = c.exec "SELECT 5"
			expect( res.values ).to eq( [["5"]] )
			55
		end

		expect( bres ).to eq( 55 )
	end

	it "should provide constants in a Ractor", :ractor do
		vals = Ractor.new(@conninfo) do |conninfo|
			[PG.library_version, PG.version_string, PG.threadsafe?, PG::VERSION, PG::POSTGRESQL_LIB_PATH]
		end.value

		expect( vals ).to eq(
			[PG.library_version, PG.version_string, PG.threadsafe?, PG::VERSION, PG::POSTGRESQL_LIB_PATH]
		)
	end

	it "native gem's C-ext file shouldn't contain any rpath or other build-related paths" do
		skip "applies to native binary gems only" unless PG::IS_BINARY_GEM
		cext_fname = $LOADED_FEATURES.grep(/pg_ext/).first
		expect(cext_fname).not_to be_nil
		cext_text = File.binread(cext_fname)
		expect(cext_text).to match(/Init_pg_ext/) # C-ext should contain the init function
		expect(cext_text).not_to match(/usr\/local/) # there should be no rpath to /usr/local/rake-compiler/ruby/x86_64-unknown-linux-musl/ruby-3.4.5/lib or so
		expect(cext_text).not_to match(/home\//) # there should be no path to /home/ or so
	end

	it "C-ext sources don't call ctype.h functions, which are undefined for bytes >= 0x80 in a plain char" do
		calls = Dir[File.expand_path("../ext/*.[ch]", __dir__)].flat_map do |fname|
			File.binread(fname).lines.each_with_index.filter_map do |line, index|
				next if line =~ %r{\A\s*(/?\*|//)}
				"#{File.basename(fname)}:#{index + 1}" if line =~ /(?<!\w)(is(alnum|alpha|blank|cntrl|digit|graph|lower|print|punct|space|upper|xdigit)|to(lower|upper))\s*\(/
			end
		end
		expect(calls).to be_empty, "use the rb_is*() functions of ruby.h instead: #{calls.join(", ")}"
	end

	it "native gem's libpq file shouldn't contain any rpath or other build-related paths" do
		skip "applies to native binary gems only" unless PG::IS_BINARY_GEM

		libpq_fname = case RUBY_PLATFORM
			when /mingw|mswin/ then "libpq.dll"
			when /linux/ then "libpq-ruby-pg.so.1"
			when /darwin/ then "libpq-ruby-pg.1.dylib"
		end

		path = File.join(PG::POSTGRESQL_LIB_PATH, libpq_fname)
		text = File.binread(path)
		expect(text).to match(/PQconnectdb/) # libpq should contain the connect function
		expect(text).not_to match(/usr\/local/) # there should be no rpath to build dirs
		expect(text).not_to match(/home\//) # there should be no path to /home/.../ports/ or so
	end

	it "encodes multi-gigabyte rows without over-doubling buffer capacity" do
		skip "requires 64-bit rb_len_t" unless RbConfig::SIZEOF["rb_len_t"].to_i >= 8

		begin
			col = ("\x00".b) * 600_000_000 # 600 MB (< Bytea max 1,073,741,822), hex-encodes to ~1.2 GB
		rescue NoMemoryError
			skip "not enough memory to allocate 600 MB test string"
		end

		encoder = PG::TextEncoder::CopyRow.new(
			type_map: PG::TypeMapByClass.new.tap { |tm|
				tm[String] = PG::TextEncoder::Bytea.new
			}
		)

		# 2 columns * ~1.2 GB = ~2.4 GB output row (previously doubled to ~4.8+ GB)
		encoded = encoder.encode([col, col])

		# CopyRow escapes '\x' as '\\x' (3 bytes) + 2 hex chars per byte, plus 1 tab and 1 newline
		col_encoded_len = 3 + col.bytesize * 2
		expected_len = col_encoded_len * 2 + 2
		expect(encoded.bytesize).to eq(expected_len)

		# CopyRow reserves worst-case escaping headroom (2 * col_encoded_len) for the final column,
		# so with the +64 MiB cap, capacity stays around expected_len + col_encoded_len + 64 MiB
		# (~3.67 GB) instead of doubling to 7.2+ GB.
		allocated_mem = ObjectSpace.memsize_of(encoded)
		expect(allocated_mem).to be >= expected_len
		expect(allocated_mem).to be < expected_len + col_encoded_len + (65 << 20)
	ensure
		col&.clear
		encoded&.clear
		GC.start
	end
end
