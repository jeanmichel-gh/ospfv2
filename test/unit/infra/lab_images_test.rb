require 'test/unit'

# The images a lab's routers run: ospfv2 (ospfd, the simulator) and
# ospfv2-bird. A lab's Forwarding section has each router ping the others'
# loopbacks, so each image carries ping.
class TestLabImages < Test::Unit::TestCase
  ROOT = File.expand_path('../../..', __dir__)
  FILES = %w[Dockerfile docker/bird/Dockerfile].freeze

  # Not in the test image, which has test/ but not the Dockerfiles.
  def test_each_router_image_has_ping
    paths = FILES.map { File.join(ROOT, _1) }
    omit('the Dockerfiles are not here') unless paths.all? { File.file?(_1) }
    paths.zip(FILES).each do |path, name|
      installs = File.read(path).scan(/apt-get install[^\n]*(?:\\\n[^\n]*)*/).join(' ')
      assert_match(/\biputils-ping\b/, installs, "#{name} installs no ping")
    end
  end
end
