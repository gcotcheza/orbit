<?php

declare(strict_types=1);

namespace Tests\Feature;

use Tests\TestCase;
use App\Models\User;
use Illuminate\Testing\TestResponse;
use PHPUnit\Framework\Attributes\Test;
use Illuminate\Support\Facades\RateLimiter;
use Symfony\Component\HttpFoundation\Response;
use Illuminate\Foundation\Testing\RefreshDatabase;

final class RefusedSignInTest extends TestCase
{
    use RefreshDatabase;

    private const MARKER = 'typed-by-the-visitor';

    private const TRIES_A_MINUTE = 20;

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

    /** @return TestResponse<Response> */
    private function tryFrom(string $address, string $email): TestResponse
    {
        return $this->withServerVariables(['REMOTE_ADDR' => $address])->postJson('/login', ['email' => $email]);
    }
}
