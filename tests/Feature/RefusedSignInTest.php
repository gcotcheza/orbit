<?php

declare(strict_types=1);

namespace Tests\Feature;

use Tests\TestCase;
use App\Models\User;
use Illuminate\Support\Facades\Log;
use Illuminate\Testing\TestResponse;
use Illuminate\Support\Facades\Route;
use PHPUnit\Framework\Attributes\Test;
use Illuminate\Support\Facades\RateLimiter;
use Illuminate\Auth\Middleware\Authenticate;
use App\Http\Middleware\RefuseLargeGuestForm;
use PHPUnit\Framework\Attributes\DataProvider;
use Symfony\Component\HttpFoundation\Response;
use Illuminate\Foundation\Testing\RefreshDatabase;
use Illuminate\Routing\Middleware\ThrottleRequests;
use Laravel\Horizon\Http\Middleware\Authenticate as HorizonToken;

final class RefusedSignInTest extends TestCase
{
    use RefreshDatabase;

    private const MARKER = 'typed-by-the-visitor';

    private const TRIES_A_MINUTE = 20;

    /** Every form a guest can send, with its named limit. */
    private const GUEST_FORMS = ['POST login' => 'login'];

    /** Laravel's own route; it asks for a signed link, which no middleware shows. */
    private const SIGNED_UPLOAD = 'PUT storage/{path}';

    #[Test]
    public function a_refused_form_leaves_its_messages_and_nothing_typed_in_the_session(): void
    {
        $this->from('/login')->post('/login', ['email' => self::MARKER, 'extra' => self::MARKER])
            ->assertRedirect('/login')
            ->assertSessionHasErrors(['email', 'password']);

        $this->assertStringNotContainsString(self::MARKER, serialize(session()->all()));
    }

    #[Test]
    public function a_wrong_password_in_a_plain_form_keeps_its_message_and_nothing_typed(): void
    {
        $user = User::factory()->create();

        $this->from('/login')->post('/login', ['email' => $user->email, 'password' => 'wrong', 'extra' => self::MARKER])
            ->assertRedirect('/login')
            ->assertSessionHasErrors(['email' => __('auth.failed')]);

        $stored = serialize(session()->all());
        $this->assertStringNotContainsString(self::MARKER, $stored);
        $this->assertStringNotContainsString($user->email, $stored);
    }

    #[Test]
    public function a_json_client_gets_the_same_answer_as_before(): void
    {
        $this->postJson('/login', ['email' => 'someone@orbit.test'])
            ->assertUnprocessable()
            ->assertExactJson([
                'message' => 'The password field is required.',
                'errors'  => ['password' => ['The password field is required.']],
            ]);
    }

    #[Test]
    public function an_email_sent_as_a_list_is_a_validation_error(): void
    {
        $this->postJson('/login', ['email' => ['a', 'b'], 'password' => 'anything'])
            ->assertUnprocessable()
            ->assertJsonValidationErrors('email');
    }

    #[Test]
    public function malformed_tries_from_one_connection_run_out(): void
    {
        foreach (range(1, self::TRIES_A_MINUTE) as $try) {
            $this->tryFrom('203.0.113.7', "name-{$try}")->assertUnprocessable();
        }

        $this->tryFrom('203.0.113.7', 'one-name-more')->assertTooManyRequests();
        $this->assertSame(1, RateLimiter::attempts(md5('login'.'pair|name-1|203.0.113.7')));
        $this->assertSame(0, RateLimiter::attempts(md5('login'.'pair|one-name-more|203.0.113.7')));

        $this->tryFrom('203.0.113.8', 'one-name-more')->assertUnprocessable();
    }

    #[Test]
    public function one_ipv6_connection_shares_a_limit_and_its_neighbour_does_not(): void
    {
        foreach (range(1, self::TRIES_A_MINUTE) as $try) {
            $this->tryFrom("2001:db8:1:1::{$try}", "name-{$try}")->assertUnprocessable();
        }

        $this->tryFrom('2001:db8:1:1:ffff::1', 'one-name-more')->assertTooManyRequests();
        $this->tryFrom('2001:db8:1:2::1', 'one-name-more')->assertUnprocessable();
    }

    #[Test]
    public function a_sign_in_above_the_size_limit_is_refused(): void
    {
        $this->call('POST', '/login', server: ['CONTENT_LENGTH' => '16384'])->assertRedirect();
        $this->call('POST', '/login', server: ['CONTENT_LENGTH' => '16385'])->assertStatus(413);
    }

    #[Test]
    public function every_write_a_guest_can_reach_is_named_here_and_has_its_limits(): void
    {
        $writes = $this->guestWrites();
        $this->assertEqualsCanonicalizing([...array_keys(self::GUEST_FORMS), self::SIGNED_UPLOAD], array_keys($writes));

        foreach (self::GUEST_FORMS as $form => $limit) {
            $wanted = [RefuseLargeGuestForm::class, ThrottleRequests::class.':'.$limit];
            $this->assertSame($wanted, array_values(array_filter($writes[$form], fn (mixed $one): bool => in_array($one, $wanted, true))), $form);
        }
    }

    #[Test]
    public function a_long_address_of_an_opened_page_is_not_kept(): void
    {
        foreach (['/login', '/', '/no-such-page', '/sanctum/csrf-cookie'] as $page) {
            $this->get($page.'?'.self::MARKER.'='.str_repeat('a', 6000));
            $stored = serialize(session()->all());
            $this->assertStringNotContainsString(self::MARKER, $stored, $page);
            $this->assertLessThan(1000, strlen($stored), $page);
        }
    }

    #[Test]
    public function a_long_address_for_after_the_sign_in_is_dropped_and_an_ordinary_one_stays(): void
    {
        $this->withSession(['url.intended' => 'http://localhost/'.str_repeat('a', 500)])->get('/login')->assertSessionMissing('url.intended');
        $this->withSession(['url.intended' => 'http://localhost/deals'])->get('/login')->assertSessionHas('url.intended');
    }

    #[Test]
    public function a_refusal_without_a_referer_goes_back_to_the_sign_in(): void
    {
        $this->post('/login', ['email' => 'someone@orbit.test'])->assertRedirect('/login')->assertSessionHasErrors('password');
    }

    /** @return array<string, array{mixed}> */
    public static function oddFields(): array
    {
        return ['a list' => [['a', 'list']], 'not UTF-8' => ["\xff@orbit.test"], 'a NUL' => ["a\0b@orbit.test"]];
    }

    #[Test]
    #[DataProvider('oddFields')]
    public function a_field_that_is_not_proper_text_is_refused_without_an_error_in_the_log(mixed $odd): void
    {
        $log = Log::spy();

        $this->post('/login', ['email' => $odd, 'password' => $odd])->assertRedirect('/login')->assertSessionHasErrors('email');

        $log->shouldNotHaveReceived('error');
    }

    #[Test]
    public function an_upload_without_a_signature_is_refused(): void
    {
        $this->put('/storage/file.txt?upload=1')->assertForbidden();
    }

    /** @return array<string, list<mixed>> The middleware of every write that asks for no sign-in and no token, by method and address. */
    private function guestWrites(): array
    {
        $writes = [];

        foreach (Route::getRoutes()->getRoutes() as $route) {
            $middleware = array_values(Route::gatherRouteMiddleware($route));
            $asksWhoYouAre = array_filter($middleware, fn (mixed $one): bool => is_string($one)
                && in_array(explode(':', $one)[0], [Authenticate::class, HorizonToken::class], true));

            if (array_diff($route->methods(), ['GET', 'HEAD', 'OPTIONS']) !== [] && $asksWhoYouAre === []) {
                $writes[implode('|', $route->methods()).' '.$route->getDomain().$route->uri()] = $middleware;
            }
        }

        return $writes;
    }

    /** @return TestResponse<Response> */
    private function tryFrom(string $address, string $email): TestResponse
    {
        return $this->withServerVariables(['REMOTE_ADDR' => $address])->postJson('/login', ['email' => $email]);
    }
}
