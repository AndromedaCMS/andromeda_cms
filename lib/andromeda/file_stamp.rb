# frozen_string_literal: true

module Andromeda
  # What a cache key needs to notice a file changing without reading it:
  # its path, modification time and size. An added or removed file changes
  # the list of paths, an edit changes the time or the size.
  module FileStamp
    module_function

    # @param file [String] an existing file.
    # @param root [String, nil] written relative to this directory when given.
    # @return [String] "path:mtime:size".
    def of(file, root: nil)
      name = root ? file.delete_prefix("#{root}#{File::SEPARATOR}") : file
      [name, File.mtime(file).to_r, File.size(file)].join(":")
    end
  end
end
