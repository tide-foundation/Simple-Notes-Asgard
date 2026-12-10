using System.Text.Json;

namespace NotesApp.Server.Notes;

// One stored note. Everything that holds user text is a cipher produced by Asgard. The store
// never sees plaintext, and it does not hold any key.
public record Note(Guid Id, string Owner, byte[] TitleCipher, byte[] BodyCipher, DateTimeOffset CreatedAt);

// A small JSON-file store, enough for a demo. Swap for a database in a real app.
public class NotesStore
{
    private readonly string _path;
    private readonly object _gate = new();
    private readonly List<Note> _notes;

    public NotesStore(IWebHostEnvironment env)
    {
        var dir = Path.Combine(env.ContentRootPath, "data");
        Directory.CreateDirectory(dir);
        _path = Path.Combine(dir, "notes.json");
        _notes = File.Exists(_path)
            ? JsonSerializer.Deserialize<List<Note>>(File.ReadAllText(_path)) ?? []
            : [];
    }

    public IReadOnlyList<Note> ForOwner(string owner)
    {
        lock (_gate) return _notes.Where(n => n.Owner == owner).OrderByDescending(n => n.CreatedAt).ToList();
    }

    public Note? Find(Guid id, string owner)
    {
        lock (_gate) return _notes.FirstOrDefault(n => n.Id == id && n.Owner == owner);
    }

    public void Add(Note note)
    {
        lock (_gate)
        {
            _notes.Add(note);
            Save();
        }
    }

    public bool Remove(Guid id, string owner)
    {
        lock (_gate)
        {
            var removed = _notes.RemoveAll(n => n.Id == id && n.Owner == owner) > 0;
            if (removed) Save();
            return removed;
        }
    }

    private void Save() => File.WriteAllText(_path, JsonSerializer.Serialize(_notes));
}
