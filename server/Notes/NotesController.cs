using System.Security.Claims;
using System.Text;
using System.Text.Json;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using NotesApp.Server.Notes;
using Ork.Models;
using Tide.Asgard.AspNetCore.Authentication;
using Tide.Asgard.AspNetCore.Authentication.SetupHelpers;
using Tide.Asgard.AspNetCore.Authentication.TokenExchange;
using Tide.Asgard.Core.PolicyHelpers;

namespace NotesApp.Server;

public record NoteRequest(string Title, string Body);

// The policy every note is locked under. Created in TideCloak the first time a note is saved.
public record LockingPolicy(string Id, ReadOnlyMemory<byte> Data)
{
	public string? ChangeRequestId { get; set; } // set while TideCloak waits for admins to approve the policy
}

[Authorize] // the caller's TideCloak token and DPoP proof must be valid
[ApiController]
[Route("api/notes")]
public class NotesController(
	IAspAsgardService asgard,
	TidecloakPolicyProvider policies,
	LockingPolicy policy,
	NotesStore store) : ControllerBase
{
	private const string Tag = "notes";          // tied to each cipher; the policy's contract judges it
	private const string UserRole = "notes-user"; // the app role that may use notes at all

	[HttpGet]
	public IActionResult List()
	{
		if (!HasRole(User, UserRole)) return Forbid();
		// Only this user's notes. Metadata only: titles are ciphers until unlocked.
		return Ok(store.ForOwner(OwnerOf(User)).Select(n => new { n.Id, n.CreatedAt }));
	}

	// Lock: the title and body are encrypted by the Tide network under the policy. This server stores
	// only the ciphers, and never holds the key.
	[RequireExchangeApproval(ApprovalRequirement.TideEnabled)] // the caller must have delegated to this backend
	[HttpPost]
	public async Task<IActionResult> Create(NoteRequest request)
	{
		if (!HasRole(User, UserRole)) return Forbid();
		if (string.IsNullOrWhiteSpace(request.Title) || string.IsNullOrEmpty(request.Body))
			return BadRequest("A note needs a title and a body.");

		if (await EnsurePolicyAsync() is IActionResult pending) return pending;

		var options = new LockOptions()
			.AddItemToLock(new ItemToLock { ItemId = "title", Tags = [Tag], Data = Encoding.UTF8.GetBytes(request.Title) })
			.AddItemToLock(new ItemToLock { ItemId = "body", Tags = [Tag], Data = Encoding.UTF8.GetBytes(request.Body) });

		var response = await asgard.CreateLockContext().UsePolicy(policy.Id).Lock(options);

		var note = new Note(
			Guid.NewGuid(),
			OwnerOf(User),
			response.GetLockedItemById("title").Cipher.ToArray(),
			response.GetLockedItemById("body").Cipher.ToArray(),
			DateTimeOffset.UtcNow);
		store.Add(note);

		return CreatedAtAction(nameof(Get), new { id = note.Id }, new { note.Id, note.CreatedAt });
	}

	// Unlock: the Tide network releases the data only if the policy allows this caller. Only the owner
	// may ask at all. Anyone else gets a 404, which does not reveal that the note exists.
	[RequireExchangeApproval(ApprovalRequirement.TideEnabled)]
	[HttpGet("{id:guid}")]
	public async Task<IActionResult> Get(Guid id)
	{
		if (!HasRole(User, UserRole)) return Forbid();

		var note = store.Find(id, OwnerOf(User));
		if (note is null) return NotFound();

		var options = new UnlockOptions()
			.AddItemToUnlock(new ItemToUnlock { ItemId = "title", Tags = [Tag], Data = note.TitleCipher })
			.AddItemToUnlock(new ItemToUnlock { ItemId = "body", Tags = [Tag], Data = note.BodyCipher });

		var response = await asgard.CreateLockContext().UsePolicy(policy.Id).Unlock(options);

		return Ok(new
		{
			note.Id,
			note.CreatedAt,
			Title = Encoding.UTF8.GetString(response.GetUnlockedItemById("title").PlainText.Span),
			Body = Encoding.UTF8.GetString(response.GetUnlockedItemById("body").PlainText.Span),
		});
	}

	[HttpDelete("{id:guid}")]
	public IActionResult Delete(Guid id)
	{
		if (!HasRole(User, UserRole)) return Forbid();
		return store.Remove(id, OwnerOf(User)) ? NoContent() : NotFound();
	}

	// Add the policy to TideCloak if it is not there. Returns 202 while an admin still has to approve it.
	private async Task<IActionResult?> EnsurePolicyAsync()
	{
		policies.SetAuthentication(await asgard.ExchangeContextTokenForApplicationToken());
		if (await policies.GetPolicy(policy.Id) is not null) return null;

		policy.ChangeRequestId ??= await policies.AddPolicyWithChangeRequest(policy.Id, policy.Data);
		if (policy.ChangeRequestId is not null)
			return Accepted(value: $"Policy {policy.Id} is awaiting approval (change request {policy.ChangeRequestId}). Try again once an admin has approved it.");

		return null;
	}

	// The JWT handler maps "sub" to NameIdentifier and drops the raw claim, so read the mapped one first.
	private static string OwnerOf(ClaimsPrincipal user) =>
		user.FindFirstValue(ClaimTypes.NameIdentifier) ?? user.FindFirstValue("sub")
		?? throw new InvalidOperationException("The token has no subject (sub) claim.");

	// Realm roles arrive as a JSON object in the realm_access claim.
	private static bool HasRole(ClaimsPrincipal user, string role)
	{
		var raw = user.FindFirstValue("realm_access");
		if (string.IsNullOrEmpty(raw)) return false;
		using var doc = JsonDocument.Parse(raw);
		return doc.RootElement.TryGetProperty("roles", out var roles)
			&& roles.EnumerateArray().Any(r => r.GetString() == role);
	}
}
