defmodule Homelab.Catalog.ImageTagTest do
  use ExUnit.Case, async: true

  alias Homelab.Catalog.ImageTag

  describe "parse/1 — version and variant" do
    test "a plain version has no variant" do
      assert %ImageTag{
               version: "1.60.1.0",
               core: "v1.60.1",
               variant: "",
               stability: :stable,
               precision: 3
             } = ImageTag.parse("v1.60.1")
    end

    test "the variant is whatever follows the longest version Composer reads" do
      assert %ImageTag{version: "8.3.14.0", core: "8.3.14", variant: "-fpm-alpine"} =
               ImageTag.parse("8.3.14-fpm-alpine")

      assert %ImageTag{version: "16.0.0.0", core: "16", variant: "-bookworm", precision: 1} =
               ImageTag.parse("16-bookworm")
    end

    test "a prerelease suffix belongs to the version, not the variant" do
      assert %ImageTag{version: "1.0.0.0-RC1", variant: "-alpine", stability: :rc} =
               ImageTag.parse("1.0.0-rc1-alpine")
    end

    test "four-part versions keep all four parts" do
      assert %ImageTag{version: "4.0.19.2979", precision: 4} = ImageTag.parse("4.0.19.2979")
    end
  end

  describe "parse/1 — linuxserver.io builds" do
    test "a trailing -lsN is a build of the version, not a variant" do
      assert %ImageTag{version: "4.0.19.2979", variant: "", build: 300} =
               ImageTag.parse("4.0.19.2979-ls300")
    end

    test "the build is taken off after a variant too" do
      assert %ImageTag{version: "1.2.0.0", variant: "-alpine", build: 7} =
               ImageTag.parse("1.2-alpine-ls7")
    end

    test "builds of one version land in the same variant" do
      assert ImageTag.parse("4.0.19.2979-ls300").variant ==
               ImageTag.parse("4.0.19.2979-ls301").variant
    end

    test "without a version in front, -lsN is not a build" do
      assert %ImageTag{version: nil, build: nil} = ImageTag.parse("amd64-ls12")
      assert %ImageTag{version: nil, build: nil} = ImageTag.parse("ls300")
    end

    test "a tag with no -lsN has no build" do
      assert ImageTag.parse("1.2.3").build == nil
    end
  end

  describe "prerelease?/1" do
    test "anything below stable is a prerelease" do
      for tag <- ["1.0.0-rc1", "2.0-beta3", "19rc2-alpine", "1.0-alpha", "1.0-dev"] do
        assert ImageTag.prerelease?(ImageTag.parse(tag)), tag
      end
    end

    test "stable versions and unversioned tags are not" do
      for tag <- ["1.0.0", "1.0.0-alpine", "1.0-patch1", "latest"] do
        refute ImageTag.prerelease?(ImageTag.parse(tag)), tag
      end
    end

    test "precision counts the numeric parts the tag spells out" do
      assert ImageTag.parse("8").precision == 1
      assert ImageTag.parse("8.3").precision == 2
      assert ImageTag.parse("8.3.14").precision == 3
    end
  end

  describe "parse/1 — tags that name no version" do
    test "words, commit hashes and arch prefixes are not versions" do
      for tag <- ["latest", "bookworm", "sha-798f815", "amd64-4.0.19"] do
        assert %ImageTag{tag: ^tag, version: nil, variant: nil} = ImageTag.parse(tag)
        refute ImageTag.versioned?(ImageTag.parse(tag))
      end
    end

    test "a Composer branch name is not a release" do
      # Composer reads `dev-main` as a branch; a branch is followed by digest, not version.
      refute ImageTag.versioned?(ImageTag.parse("dev-main"))
    end
  end
end
