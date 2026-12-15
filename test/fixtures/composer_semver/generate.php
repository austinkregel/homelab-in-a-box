<?php

/*
 * Records what composer/semver itself answers, so Homelab.Catalog.Version is tested
 * against Composer's behaviour rather than against a reading of it.
 *
 * Inputs are Composer's own test-provider data plus `tags.txt`, real container tags
 * taken from Docker Hub, GHCR, lscr.io, Quay, ECR Public and a self-hosted registry.
 *
 * Regenerate:
 *
 *   git clone https://github.com/composer/semver /tmp/semver
 *   git -C /tmp/semver checkout 3.6.1
 *   php test/fixtures/composer_semver/generate.php /tmp/semver \
 *     > test/fixtures/composer_semver/expected.json
 */

namespace PHPUnit\Framework {
    // Composer's test classes extend TestCase; only their static data providers are
    // called here, so an empty base class is enough to load them without PHPUnit.
    abstract class TestCase
    {
    }
}

namespace {
    use Composer\Semver\Comparator;
    use Composer\Semver\Semver;
    use Composer\Semver\VersionParser;
    use Composer\Semver\Tests\ComparatorTest;
    use Composer\Semver\Tests\SemverTest;
    use Composer\Semver\Tests\VersionParserTest;

    if ($argc !== 2) {
        fwrite(STDERR, "usage: php generate.php <path to composer/semver checkout>\n");
        exit(1);
    }

    $root = rtrim($argv[1], '/');

    spl_autoload_register(function ($class) use ($root) {
        $prefix = 'Composer\\Semver\\';
        if (strpos($class, $prefix) !== 0) {
            return;
        }
        $relative = str_replace('\\', '/', substr($class, strlen($prefix)));
        $file = strpos($relative, 'Tests/') === 0
            ? $root . '/tests/' . substr($relative, 6) . '.php'
            : $root . '/src/' . $relative . '.php';
        if (is_file($file)) {
            require $file;
        }
    });

    // The test files declare `namespace Composer\Semver;`, not `...\Tests`, so load them
    // by path and refer to them by their declared names.
    require $root . '/tests/VersionParserTest.php';
    require $root . '/tests/SemverTest.php';
    require $root . '/tests/ComparatorTest.php';

    $parser = new VersionParser();
    $tags = array_values(array_filter(array_map('trim', file(__DIR__ . '/tags.txt'))));

    $firsts = function (array $rows) {
        return array_map(function ($row) {
            return $row[0];
        }, array_values($rows));
    };

    // --- normalize + stability ------------------------------------------------------
    $versionInputs = array_merge(
        $firsts(\Composer\Semver\VersionParserTest::isValidVersions()),
        $firsts(\Composer\Semver\VersionParserTest::successfulNormalizedVersions()),
        $firsts(\Composer\Semver\VersionParserTest::failingNormalizedVersions()),
        array_map(function ($row) {
            return $row[1];
        }, \Composer\Semver\VersionParserTest::stabilityProvider()),
        $tags
    );
    $versionInputs = array_values(array_unique($versionInputs));

    $normalize = array();
    $stability = array();
    $normalized = array();
    foreach ($versionInputs as $input) {
        try {
            $n = $parser->normalize($input);
            $normalize[] = array('input' => $input, 'normalized' => $n);
            $normalized[$input] = $n;
        } catch (\UnexpectedValueException $e) {
            $normalize[] = array('input' => $input, 'error' => true);
        }
        $stability[] = array('input' => $input, 'stability' => VersionParser::parseStability($input));
    }

    // --- version_compare over normalized versions -----------------------------------
    // Pairwise over a spread that covers every stability and segment count, plus the
    // provider pairs Composer's own Comparator tests use.
    $compareSet = array(
        '1', '1.0', '1.0.0', '1.0.0.0', '1.0.1', '1.1', '1.10', '1.2', '2', '10.0', '0.9',
        '1.0-dev', '1.0-alpha', '1.0-alpha1', '1.0-alpha2', '1.0-a3', '1.0-beta', '1.0-b2',
        '1.0-RC', '1.0-RC1', '1.0-rc2', '1.0-patch1', '1.0-p2', '1.0-pl3', '1.0.0-beta.11',
        '2020.01.01', '2020-01-02', '20200103', 'v1.2.3', '1.2.3.4', '8.3.37', '8.4.0RC1',
    );
    $compareNormalized = array();
    foreach ($compareSet as $v) {
        $compareNormalized[] = $parser->normalize($v);
    }
    $compare = array();
    foreach ($compareNormalized as $a) {
        foreach ($compareNormalized as $b) {
            $compare[] = array('a' => $a, 'b' => $b, 'result' => version_compare($a, $b));
        }
    }

    $comparator = array();
    foreach (\Composer\Semver\ComparatorTest::compareProvider() as $row) {
        list($a, $op, $b) = $row;
        $comparator[] = array('a' => $a, 'operator' => $op, 'b' => $b, 'result' => Comparator::compare($a, $op, $b));
    }

    // --- constraint parsing ---------------------------------------------------------
    $constraintInputs = array_merge(
        $firsts(\Composer\Semver\VersionParserTest::simpleConstraints()),
        $firsts(\Composer\Semver\VersionParserTest::wildcardConstraints()),
        $firsts(\Composer\Semver\VersionParserTest::tildeConstraints()),
        $firsts(\Composer\Semver\VersionParserTest::caretConstraints()),
        $firsts(\Composer\Semver\VersionParserTest::hyphenConstraints()),
        $firsts(\Composer\Semver\VersionParserTest::constraintProvider()),
        $firsts(\Composer\Semver\VersionParserTest::multiConstraintProvider()),
        $firsts(\Composer\Semver\VersionParserTest::multiConstraintProvider2()),
        $firsts(\Composer\Semver\VersionParserTest::failingConstraints()),
        array_map(function ($row) {
            return $row[1];
        }, \Composer\Semver\SemverTest::satisfiesProviderPositive()),
        array_map(function ($row) {
            return $row[1];
        }, \Composer\Semver\SemverTest::satisfiesProviderNegative())
    );
    $constraintInputs = array_values(array_unique($constraintInputs));

    $constraints = array();
    $parsed = array();
    foreach ($constraintInputs as $input) {
        try {
            $parser->parseConstraints($input);
            $constraints[] = array('input' => $input, 'valid' => true);
            $parsed[] = $input;
        } catch (\Exception $e) {
            $constraints[] = array('input' => $input, 'valid' => false);
        }
    }

    // --- satisfies ------------------------------------------------------------------
    // Composer's own satisfies cases, then every parsable constraint against a version
    // spread and a sample of the real tags that normalize.
    $satisfies = array();
    foreach (\Composer\Semver\SemverTest::satisfiesProvider() as $row) {
        list($expected, $version, $constraint) = $row;
        $satisfies[] = array('version' => $version, 'constraint' => $constraint, 'result' => Semver::satisfies($version, $constraint));
    }

    $tagSample = array();
    $i = 0;
    foreach ($normalized as $input => $n) {
        if (in_array($input, $tags, true) && ($i++ % 12) === 0) {
            $tagSample[] = $input;
        }
    }
    $versionSpread = array_merge($compareSet, array('2.0', '2.0.5', '2.0.6', '3.0', '3.0.1', '0.0.3', '0.1.2', '1.2.3-beta.2', 'dev-master', 'dev-foo'), $tagSample);
    $versionSpread = array_values(array_unique($versionSpread));

    foreach ($parsed as $constraint) {
        foreach ($versionSpread as $version) {
            try {
                $result = Semver::satisfies($version, $constraint);
            } catch (\UnexpectedValueException $e) {
                continue;
            }
            $satisfies[] = array('version' => $version, 'constraint' => $constraint, 'result' => $result);
        }
    }

    // --- sort -----------------------------------------------------------------------
    $sort = array();
    foreach (\Composer\Semver\SemverTest::sortProvider() as $row) {
        $sort[] = array('input' => $row[0], 'sorted' => Semver::sort($row[0]));
    }
    $sortableTags = array_keys($normalized);
    $sortableTags = array_values(array_filter($sortableTags, function ($t) use ($tags) {
        return in_array($t, $tags, true);
    }));
    $sort[] = array('input' => $sortableTags, 'sorted' => Semver::sort($sortableTags));

    echo json_encode(array(
        'source' => array('package' => 'composer/semver', 'version' => '3.6.1', 'php' => PHP_VERSION),
        'normalize' => $normalize,
        'stability' => $stability,
        'compare' => $compare,
        'comparator' => $comparator,
        'constraints' => $constraints,
        'satisfies' => $satisfies,
        'sort' => $sort,
    ), JSON_UNESCAPED_SLASHES) . "\n";
}
