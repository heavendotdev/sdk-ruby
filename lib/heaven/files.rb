# frozen_string_literal: true

module Heaven
  # A file or folder in a sandbox.
  # [path] where it is, an absolute path.
  # [kind] file, directory, symlink or other. A link is not followed.
  # [size] in bytes. For a folder it is not the size of what is in it.
  SandboxEntry = Data.define(:path, :kind, :size)

  # Reads and changes the files of a running sandbox. Use Sandbox#fs. A
  # project key needs the +files+ permission.
  #
  # A relative path starts in /work, also the new path of #rename. #write and
  # #copy_from_local replace a file that is there. #mkdir and #rename replace
  # nothing.
  #
  # The code +path_not_found+ means that nothing is at the path. +not_found+ is
  # about the sandbox, or comes from a Heaven without these calls. A sandbox
  # that was started before Heaven had them answers +sandbox_outdated+ until
  # you stop and start it.
  #
  # Every change but a copy and a #write of more than 1 MiB takes
  # +idempotency_key+, and sending it again with the same key never makes it
  # twice. The code +outcome_unknown+ means that the sandbox did not confirm a
  # change, so it may have been made. Look at the path before you make it
  # again. The same key only gets the same answer, and a new one can make the
  # change twice.
  class SandboxFiles
    # The largest file that one request carries.
    DIRECT = 1024 * 1024
    private_constant :DIRECT

    def initialize(api, sandbox) # :nodoc:
      @api = api
      @sandbox = sandbox
    end

    # Read a file of any size as a binary String. All of it is in memory, so
    # take #copy_to_local for a file that is too large for that. Raises
    # +path_not_found+ if nothing is at +path+ and +file_refused+ if it is no
    # file, or one of more than 1 MiB that says a wrong size, as in /proc. A
    # program that writes to the file meanwhile can leave you with a mix of old
    # and new.
    def read(path)
      path = Wire.literal(path, "path")
      begin
        call(Contract.download_request(@sandbox, path: path))
      rescue Error => e
        # It can be too large for one answer, a folder or not there at all.
        raise unless %w[file_refused too_large].include?(e.code)

        found = stat(path)
        raise Folder.refuse(path, "is a folder") if found.kind == "directory"

        # A copy goes by the text of a path, so it gets the system's own.
        bytes, changed = Folder.read(@api.client, @sandbox, found.path)
        # A file that says a wrong size, as in /proc, comes cut off.
        raise e if changed && bytes.bytesize <= DIRECT

        bytes
      end
    end

    # Write a String of any size to a file, byte for byte, and return its size
    # in bytes. The folder must be there. A new file takes the place of an old
    # one once all of it has arrived, and only root can read it. A folder is
    # never replaced.
    #
    # More than 1 MiB goes as a copy in several requests. That takes no
    # +idempotency_key+, and raises +invalid_request+ before it sends anything if
    # you set one. It also raises +file_refused+ if there is a link at +path+,
    # which a smaller file replaces. When Error#outcome_unknown? is true after
    # it, the file may have been written, so look at the path first.
    def write(path, data, idempotency_key: nil)
      path = Wire.literal(path, "path")
      bytes = String.try_convert(data)&.b
      raise ArgumentError, "data must be a String. Nothing was sent." if bytes.nil?

      if bytes.bytesize <= DIRECT
        request = Contract.upload_request(@sandbox, path: path, content: bytes)
        return call(request, idempotency_key) { Wire.answer(Contract::UploadResult, _1, :bytes).bytes }
      end
      unless idempotency_key.nil?
        raise Error.new("A write of more than 1 MiB takes no idempotency_key, and this file has #{bytes.bytesize} bytes. " \
                        "Write it without one. Nothing was sent.", code: "invalid_request", field: "idempotency_key", idempotency_key: idempotency_key)
      end

      Folder.write(@api.client, @sandbox, replaceable(path), bytes)
    end

    # Copy a file or a whole folder into the sandbox. This is Sandbox#upload.
    def copy_from_local(local, remote)
      Folder.upload(@api.client, @sandbox, File.path(local), Wire.literal(remote, "remote"))
    end

    # Copy a file or a whole folder out of the sandbox. This is
    # Sandbox#download.
    def copy_to_local(remote, local)
      Folder.download(@api.client, @sandbox, Wire.literal(remote, "remote"), File.path(local))
    end

    # What is in a folder, as an Array of SandboxEntry. It reads every page.
    def list(path)
      path = Wire.literal(path, "path")
      pages { |cursor| Contract.fs_list_request(@sandbox, path: path, limit: Contract::MAX_PAGE, cursor: cursor) }
    end

    # Everything below the folder +path+ whose path from there contains
    # +query+. So a folder that matches brings all that is in it. +query+ is
    # plain text in upper and lower case as written, and not a pattern. It reads
    # every page.
    def search(path, query)
      path = Wire.literal(path, "path")
      query = Wire.literal(query, "query")
      pages { |cursor| Contract.fs_search_request(@sandbox, path: path, query: query, limit: Contract::MAX_PAGE, cursor: cursor) }
    end

    # One SandboxEntry. Raises +path_not_found+ if nothing is there.
    def stat(path)
      reply = call(Contract.fs_stat_request(@sandbox, path: Wire.literal(path, "path")))
      Wire.entry(Contract::FSStat.from(reply).entry)
    end

    # Whether anything is at +path+.
    def exist?(path)
      reply = call(Contract.fs_exists_request(@sandbox, path: Wire.literal(path, "path")))
      Contract::FSExists.from(reply).exists
    end

    # Make a folder. Raises +path_exists+ if something is already there. With
    # +parents+ true, also make the folders above it that are missing, and take
    # a folder that is already there for done.
    def mkdir(path, parents: nil, idempotency_key: nil)
      call(Contract.fs_mkdir_request(@sandbox, path: Wire.literal(path, "path"), parents: parents), idempotency_key) { Contract::FSChange.from(_1) }
      nil
    end

    # Remove a file, a link or an empty folder. It never removes what is
    # inside a folder.
    def remove(path, idempotency_key: nil)
      call(Contract.fs_remove_request(@sandbox, path: Wire.literal(path, "path")), idempotency_key) { Contract::FSChange.from(_1) }
      nil
    end

    # Give a file, folder or link the path +to+. Raises +path_exists+ if
    # something is already there.
    def rename(path, to, idempotency_key: nil)
      request = Contract.fs_rename_request(@sandbox, path: Wire.literal(path, "path"), to: Wire.literal(to, "to"))
      call(request, idempotency_key) { Contract::FSChange.from(_1) }
      nil
    end

    # Replace +old_text+ with +new_text+ in a text file. +old_text+ must be in
    # the file exactly once, and an empty +new_text+ takes it out. With
    # +expected_sha256+, the SHA-256 digest of the file as you read it, a file
    # that changed since is left alone. Returns the digest of the new content,
    # the +expected_sha256+ of a next edit. An answer without it raises
    # +no_answer+, so a next edit is never sent without its check. Read the file
    # again then.
    #
    # Both texts have up to 1 MiB together, and so does the file, before and
    # after. A new file takes the old one's place, with its owner and
    # permissions. So another hard link to the old one keeps the old content.
    def edit(path, old_text, new_text, expected_sha256: nil, idempotency_key: nil)
      old_text = Wire.text(old_text, "old_text")
      raise ArgumentError, "old_text is empty. Nothing was sent." if old_text.empty?

      request = Contract.fs_edit_request(@sandbox, path: Wire.literal(path, "path"), old_text: old_text,
                                                   new_text: Wire.text(new_text, "new_text"), expected_sha256: expected_sha256)
      call(request, idempotency_key) { Wire.digest(_1) }
    end

    def inspect = "#<#{self.class.name} sandbox=#{@sandbox.inspect}>"

    private

    def call(request, idempotency_key = nil, &result)
      @api.client.call(request, idempotency_key: idempotency_key, &result)
    end

    # The entries of every page. The block makes the request for the page at
    # a cursor.
    def pages(&request)
      entries = []
      @api.pages(request, "next") do |page|
        entries.concat(Contract::FSPage.from(page).entries.map { Wire.entry(_1) })
      end
      entries
    end

    # Where a large file goes. A copy goes by the text of a path, follows a link
    # there and makes the folders that are missing. A write in one request does
    # none of that.
    def replaceable(path)
      cut = path.rindex("/")
      name = cut ? path[(cut + 1)..] : path
      raise Folder.refuse(path, "names a folder and not a file. Nothing was sent") if ["", ".", ".."].include?(name)

      begin
        found = stat(path)
      rescue Error => e
        raise unless e.code == "path_not_found"

        # With the slash at its end, a link to a folder is that folder.
        return File.join(stat(cut ? path[0..cut] : ".").path, name)
      end
      return found.path if found.kind == "file"

      what = { "symlink" => "a link", "directory" => "a folder" }.fetch(found.kind, "no regular file")
      raise Folder.refuse(path, "is #{what}, and a write of more than 1 MiB only replaces a file. Nothing was sent")
    end
  end
end
