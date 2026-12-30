<?php

declare(strict_types=1);

namespace Tests\Unit\Standards;

use PHPUnit\Framework\TestCase;
use Symfony\Component\Yaml\Yaml;
use PHPUnit\Framework\Attributes\Test;

/**
 * The container is the truth for every pin here; the files below only quote it
 * (docs/DECISIONS.md).
 */
final class ToolchainPinsTest extends TestCase
{
    /** Each pinned Composer release => the PluginInterface::PLUGIN_API_VERSION it writes into composer.lock. */
    private const COMPOSER_PLUGIN_API = [
        '2.11.4' => '2.11.0',
    ];

    /** How often each compose file names a database's image; production's redis has a one-shot beside it. */
    private const DATABASE_IMAGES = [
        'postgres' => [
            'docker-compose.yml'                                => 1,
            'docker-compose.ci.yml'                             => 0,
            'docker-compose.e2e.yml'                            => 1,
            'docker-compose.e2e-lane.yml'                       => 0,
            'scripts/tests/fixtures/e2e-compose/privileged.yml' => 1,
        ],
        'redis' => [
            'docker-compose.yml'                                => 2,
            'docker-compose.ci.yml'                             => 0,
            'docker-compose.e2e.yml'                            => 1,
            'docker-compose.e2e-lane.yml'                       => 0,
            'scripts/tests/fixtures/e2e-compose/privileged.yml' => 1,
        ],
    ];

    #[Test]
    public function the_playwright_driver_matches_the_browser_image(): void
    {
        $this->assertSame(
            $this->matched('/^PLAYWRIGHT_VERSION=\'([^\']+)\'$/m', 'scripts/e2e.sh'),
            $this->package()['devDependencies']['@playwright/test'] ?? null,
            'The Playwright driver in package.json and the browser image in scripts/e2e.sh are '
            .'different versions. Playwright refuses to drive browsers it did not ship with, so '
            .'the browser gate cannot start until these two strings are identical.'
        );
    }

    #[Test]
    public function the_nvmrc_matches_the_node_image(): void
    {
        $this->assertSame(
            $this->matched('/^\s*image:\s*node:(\S+)-alpine\s*$/m', 'docker-compose.yml'),
            trim($this->read('.nvmrc')),
            '.nvmrc names a different Node than the assets container runs. The image tag is the '
            .'pin; .nvmrc exists to tell a person and their version manager what it is.'
        );
    }

    #[Test]
    public function the_browser_gate_runs_the_images_production_runs(): void
    {
        $production = $this->read('docker-compose.yml');
        $copies = [
            'node'     => $this->read('scripts/e2e.sh'),
            'postgres' => $this->read('docker-compose.e2e.yml'),
            'redis'    => $this->read('docker-compose.e2e.yml'),
        ];

        foreach ($copies as $image => $copy) {
            preg_match('/\b'.$image.':(\S+)-alpine\b/', $production, $pinned);
            preg_match_all('/\b'.$image.':(\S+)-alpine\b/', $copy, $quoted);

            $this->assertNotEmpty($quoted[1], "The browser gate no longer names a {$image} image.");
            $this->assertSame(
                [$pinned[1] ?? null],
                array_values(array_unique($quoted[1])),
                "The browser gate runs a different {$image} than docker-compose.yml pins, so it "
                .'tests a runtime production does not have.'
            );
        }
    }

    /** A tag can be pushed again, so the digest says which build runs. docs/DECISIONS.md, databases-move-by-hand */
    #[Test]
    public function every_compose_file_runs_one_build_of_each_database(): void
    {
        $onDisk = array_map(basename(...), glob(dirname(__DIR__, 3).'/docker-compose*.yml') ?: []);
        $onDisk[] = 'scripts/tests/fixtures/e2e-compose/privileged.yml';

        foreach (self::DATABASE_IMAGES as $database => $copies) {
            $this->assertEqualsCanonicalizing(
                array_keys($copies),
                $onDisk,
                "A compose file was added or removed: say in DATABASE_IMAGES how often it names {$database}."
            );
            $builds = [];

            foreach ($copies as $file => $times) {
                $images = array_column(Yaml::parse($this->read($file))['services'] ?? [], 'image');
                $named = preg_grep('/(^|\/)'.$database.'(?![\w.\/-])/', $images) ?: [];

                $this->assertCount($times, $named, "{$file} should name the {$database} image {$times} time(s).");
                array_push($builds, ...array_values($named));
            }

            foreach ($builds as $build) {
                $this->assertMatchesRegularExpression(
                    '/^'.$database.':\d+(\.\d+)+-alpine@sha256:[0-9a-f]{64}$/',
                    $build,
                    "{$build} is not {$database}:<exact version>-alpine@sha256:<digest>."
                );
            }

            $this->assertCount(1, array_unique($builds), "The compose files run more than one {$database}: ".implode(', ', $builds));
        }
    }

    /** docs/DECISIONS.md, the-stock-images-are-built-to-their-package-floors */
    #[Test]
    public function the_browser_gate_builds_web_from_productions_dockerfile(): void
    {
        foreach (['docker-compose.yml', 'docker-compose.e2e.yml'] as $file) {
            $services = Yaml::parse($this->read($file))['services'] ?? [];

            $this->assertSame(
                './docker/web',
                $services['web']['build']['context'] ?? null,
                "{$file} no longer builds web from ./docker/web, so it runs a stock image "
                .'below the package floors, or one the other file does not.'
            );
        }
    }

    #[Test]
    public function the_declared_node_engine_matches_the_nvmrc(): void
    {
        $nvmrc = trim($this->read('.nvmrc'));
        $engine = $this->package()['engines']['node'] ?? null;

        $this->assertIsString($engine, 'package.json declares no engines.node.');
        $this->assertSame(
            explode('.', $nvmrc)[0].'.x',
            $engine,
            "package.json allows Node '{$engine}' where .nvmrc pins '{$nvmrc}'. npm warns against "
            .'the engines range, not against .nvmrc, so a widened range is how a wrong Node gets in.'
        );
    }

    #[Test]
    public function the_composer_platform_matches_the_php_image(): void
    {
        $platform = $this->composer()['config']['platform']['php'] ?? null;

        $this->assertIsString($platform, 'composer.json declares no config.platform.php.');
        $this->assertSame(
            $this->matched('/^FROM php:(\S+)-fpm-alpine\s*$/m', 'docker/app/Dockerfile'),
            $platform,
            "composer.json resolves for PHP '{$platform}', which is not the PHP the app "
            .'image is built from. Composer would pick packages for a PHP the site does not run.'
        );
    }

    #[Test]
    public function the_app_image_pins_its_card_1263_package_floors(): void
    {
        $this->assertMatchesRegularExpression(
            '/^\s*apk add --no-cache \'libxml2>=2\.13\.9-r5\' \'brotli-libs>=1\.2\.1-r0\' '
            .'\'curl>=8\.23\.0-r0\' \'libcurl>=8\.23\.0-r0\'; \\\\$/m',
            $this->read('docker/app/Dockerfile'),
            'docker/app/Dockerfile no longer holds libxml2, brotli-libs, curl and libcurl at their card 1263 '
            .'floors, so the image can ship the base image\'s vulnerable ones. The quotes keep `>` from being a redirect.'
        );
    }

    #[Test]
    public function every_pecl_extension_in_the_app_image_names_an_exact_version(): void
    {
        $dockerfile = (string) preg_replace('/\\\\\r?\n/', ' ', $this->read('docker/app/Dockerfile'));
        preg_match_all('/\bpecl install\b([^;&|\\\\\n]*)/', $dockerfile, $installs);
        $packages = preg_split('/\s+/', trim(implode(' ', $installs[1])), -1, PREG_SPLIT_NO_EMPTY) ?: [];
        $packages = array_values(array_filter($packages, fn (string $word): bool => ! str_starts_with($word, '-')));

        $this->assertNotEmpty($packages, 'docker/app/Dockerfile names no package after `pecl install`, so nothing here checks its pins.');
        foreach ($packages as $package) {
            $this->assertMatchesRegularExpression(
                '/^[a-z0-9_]+-\d+\.\d+\.\d+$/',
                $package,
                "docker/app/Dockerfile runs `pecl install {$package}` without an exact version, so each build takes "
                .'whatever PECL serves that day. Write it as <name>-X.Y.Z, the version production runs.'
            );
        }
    }

    /** decision: composer-is-pinned-by-version */
    #[Test]
    public function the_lock_was_resolved_by_a_composer_of_the_pinned_plugin_api(): void
    {
        $this->assertSame(
            1,
            preg_match_all('#^COPY --from=(\S+) /usr/bin/composer /usr/bin/composer$#m', $this->read('docker/app/Dockerfile'), $copies),
            'docker/app/Dockerfile should copy the composer binary out of one named image, in one line, so the '
            .'Composer that installs production can be read from the file.'
        );
        if (preg_match('#^composer:(\d+\.\d+\.\d+)@sha256:[0-9a-f]{64}$#', $copies[1][0], $version) !== 1) {
            $this->fail(
                "docker/app/Dockerfile copies Composer from `{$copies[1][0]}`, which is not composer:<x.y.z>@sha256:<digest>; "
                .'without the full version and its digest it is whatever the registry pushed last.'
            );
        }

        $pinned = $version[1];
        $this->assertArrayHasKey(
            $pinned,
            self::COMPOSER_PLUGIN_API,
            "docker/app/Dockerfile pins Composer {$pinned}, which this test has no plugin API version for. Add the pair "
            .'(PluginInterface::PLUGIN_API_VERSION in that release) in the same commit as the bump.'
        );

        $lock = $this->decoded('composer.lock');
        $this->assertArrayHasKey('plugin-api-version', $lock, 'composer.lock records no plugin-api-version, so nothing says which Composer resolved it.');
        $this->assertSame(
            self::COMPOSER_PLUGIN_API[$pinned],
            $lock['plugin-api-version'],
            "composer.lock was resolved by a Composer of another plugin API than the pinned {$pinned}, and production "
            ."installs it with the pin. Re-resolve it with composer update --lock under composer:{$pinned}, or bump the "
            .'pin and COMPOSER_PLUGIN_API together.'
        );
    }

    private function matched(string $pattern, string $relative): string
    {
        if (preg_match($pattern, $this->read($relative), $found) !== 1) {
            $this->fail("{$relative} no longer states its version where {$pattern} looks for it.");
        }

        return $found[1];
    }

    /** @return array<string, mixed> */
    private function package(): array
    {
        return $this->decoded('package.json');
    }

    /** @return array<string, mixed> */
    private function composer(): array
    {
        return $this->decoded('composer.json');
    }

    /** @return array<string, mixed> */
    private function decoded(string $relative): array
    {
        $decoded = json_decode($this->read($relative), true);

        $this->assertIsArray($decoded, "{$relative} is not valid JSON.");

        return $decoded;
    }

    private function read(string $relative): string
    {
        $path = __DIR__.'/../../../'.$relative;

        $this->assertFileExists($path, "{$relative} is missing: the pin it carries is not declared anywhere.");

        $contents = file_get_contents($path);

        $this->assertIsString($contents, "{$relative} could not be read.");

        return $contents;
    }
}
